local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local view = require('git_workbench.view')
local M = {}
local checkouts = {}
local source_namespace = vim.api.nvim_create_namespace('git-workbench-review-source')

local function value(item, fallback)
  if item == nil or item == vim.NIL then return fallback end
  return item
end

local function encode(text)
  return (tostring(text):gsub('[^%w%-%._~]', function(char) return ('%%%02X'):format(char:byte()) end))
end

function M.remote(url, name, hosts)
  local host, path = url:match('^%a[%w+.-]*://([^/]+)/(.+)$')
  if not host then host, path = url:match('^([^/]+@[^:/]+):(.+)$') end
  if not host or not path then return end
  host = host:gsub('^.*@', ''):lower()
  if not host:match('^[%w.-]+:?%d*$') then return end
  path = path:gsub('/$', ''):gsub('%.git$', '')
  if not path:match('^[%w_./-]+/[%w_.-]+$') then return end
  local host_config = (hosts or {})[host]
  local provider = type(host_config) == 'table' and host_config.provider or host_config
  provider = provider or ({ ['github.com'] = 'github', ['gitlab.com'] = 'gitlab' })[host]
  if provider ~= 'github' and provider ~= 'gitlab' then return end
  if type(host_config) == 'table' then host = host_config.hostname or host end
  local prefix = provider == 'github' and 'repos/' .. path or 'projects/' .. encode(path)
  return { host = host, path = path, name = name, provider = provider, prefix = prefix, url = 'https://' .. host .. '/' .. path }
end

function M.request(remote, endpoint, method, data)
  local executable = remote.provider == 'github' and 'gh' or 'glab'
  local args = { executable, 'api', '--hostname', remote.host, '-X', method or 'GET' }
  local stdin
  if data then
    vim.list_extend(args, { '--input', '-' })
    stdin = vim.json.encode(data)
  end
  args[#args + 1] = endpoint
  return args, stdin
end

function M.api(repo, remote, endpoint, method, data)
  local args, stdin = M.request(remote, endpoint, method, data)
  if vim.fn.executable(args[1]) ~= 1 then error('Install and authenticate ' .. args[1] .. ' to use this review action.', 0) end
  local result = git.process(args, { cwd = repo.root, stdin = stdin, env = { GH_PROMPT_DISABLED = '1', GIT_TERMINAL_PROMPT = '0' } })
  if result.code ~= 0 then error(git.error(result), 0) end
  if vim.trim(result.stdout or '') == '' then return {} end
  return vim.json.decode(result.stdout)
end

local function pages(repo, remote, endpoint)
  local results, page = {}, 1
  repeat
    local separator = endpoint:find('?', 1, true) and '&' or '?'
    local items = M.api(repo, remote, endpoint .. separator .. 'per_page=100&page=' .. page)
    vim.list_extend(results, items)
    page = page + 1
    if #items < 100 then return results end
  until false
end

local function pulls(remote)
  return remote.prefix .. (remote.provider == 'github' and '/pulls' or '/merge_requests')
end

local function request_id(remote, item)
  return remote.provider == 'github' and item.number or item.iid
end

local function remotes(session, ctx, callback)
  ctx.run(session, function()
    local choices = {}
    for _, name in ipairs(require('git_workbench.push').remotes(session.repo)) do
      local url = git.line(git.run(session.repo, { 'remote', 'get-url', '--', name }))
      local parsed = M.remote(url, name, ctx.config().review_hosts)
      if parsed then choices[#choices + 1] = parsed end
    end
    if #choices == 0 then error('Add a GitHub or GitLab remote, or configure review_hosts for a self-hosted instance.', 0) end
    return choices
  end, function(choices)
    if #choices == 1 then callback(choices[1]); return end
    ctx.select(choices, 'Review repository', function(remote) return remote.name .. '  ·  ' .. remote.host .. '/' .. remote.path end, callback)
  end)
end

local function edit_body(session, ctx, name, submit)
  local scratch = view.open(session, name, 'below', session.anchor)
  vim.bo[scratch.buf].filetype = 'markdown'
  vim.bo[scratch.buf].modifiable = true
  vim.api.nvim_buf_set_lines(scratch.buf, 0, -1, false, { '' })
  vim.wo[scratch.win].winbar = 'Review message  ·  Ctrl-S submit'
  vim.wo[scratch.win].wrap = true
  vim.bo[scratch.buf].modified = false
  view.map(scratch, { 'n', 'i' }, '<C-s>', function()
    local text = table.concat(vim.api.nvim_buf_get_lines(scratch.buf, 0, -1, false), '\n')
    ctx.confirm('Submit this review message?', function()
      submit(text, function()
        vim.bo[scratch.buf].modified = false
        if vim.api.nvim_win_is_valid(scratch.win) then vim.api.nvim_win_close(scratch.win, false) end
      end)
    end)
  end, 'Submit review message')
end

function M.diff_rows(patch)
  local rows, old, new, position = {}, nil, nil, nil
  for _, line in ipairs(vim.split(patch, '\n', { plain = true })) do
    if position then position = position + 1 end
    local first, second = line:match('^@@ %-(%d+)[^ ]* %+(%d+)')
    local side, number, hl, old_line, new_line
    if first then
      old, new = tonumber(first), tonumber(second)
      position = position or 0
      hl = 'DiffChange'
    elseif old and new and line:sub(1, 1) == '-' then
      side, number, old, hl = 'LEFT', old, old + 1, 'DiffDelete'
    elseif old and new and line:sub(1, 1) == '+' then
      side, number, new, hl = 'RIGHT', new, new + 1, 'DiffAdd'
    elseif old and new and line:sub(1, 1) == ' ' then
      old_line, new_line = old, new
      side, number, old, new = 'RIGHT', new, old + 1, new + 1
    end
    rows[#rows + 1] = { text = view.display(line), hl = hl, side = side, number = number,
      position = position, old_line = old_line, new_line = new_line }
  end
  return rows
end

local function read_progress(session, remote, number)
  local key = fs.digest(remote.host .. '/' .. remote.path .. '/' .. number)
  local path = session.repo.state_path .. '.review-' .. key
  local bytes = fs.read(path)
  return bytes and vim.mpack.decode(bytes) or { viewed = {}, drafts = {} }, path
end

local function write_progress(path, progress)
  assert(fs.atomic(path, vim.mpack.encode(progress)))
end

local function show_diff(session, ctx, remote, item, endpoint)
  local github = remote.provider == 'github'
  local number = request_id(remote, item)
  ctx.run(session, function() return pages(session.repo, remote, endpoint .. (github and '/files' or '/diffs')) end, function(files)
    local progress = read_progress(session, remote, number)
    local function file_key(file)
      return fs.digest((file.filename or file.new_path) .. '\0' .. value(file.sha, value(file.patch or file.diff, '')))
    end
    ctx.select(files, 'Changed files', function(file)
      return (progress.viewed[file_key(file)] and '[x] ' or '[ ] ') .. (file.filename or file.new_path)
    end, function(file)
      local pane = view.open(session, 'review-file', 'right', session.anchor)
      local patch = value(github and file.patch or file.diff, '')
      local rows = M.diff_rows(patch)
      table.insert(rows, 1, { text = (file.filename or file.new_path) .. '  ·  c Comment  s Suggest  v Viewed', hl = 'Title' })
      if patch == '' then rows[2] = { text = 'The server did not include a textual diff.', hl = 'Comment' } end
      view.rows(pane, rows)
      local function add(suggestion)
        local row = view.row(pane)
        if not row or not row.number then return end
        edit_body(session, ctx, 'inline-review-message', function(body, done)
          if vim.trim(body) == '' then error('Enter a comment.', 0) end
          if suggestion then body = '```suggestion\n' .. body .. '\n```' end
          local function publish(destination)
            ctx.run(session, function()
            if github then
              if destination == 'Save draft' then
                local latest, path = read_progress(session, remote, number)
                latest.drafts[#latest.drafts + 1] = {
                  path = file.filename, commit = item.head.sha, body = body, position = row.position,
                }
                write_progress(path, latest)
                return
              end
              return M.api(session.repo, remote, endpoint .. '/comments', 'POST', {
                body = body, path = file.filename, commit_id = item.head.sha, line = row.number, side = row.side,
              })
            end
            local refs = value(item.diff_refs)
            if not refs or not refs.head_sha then error('GitLab has not prepared the diff position yet.', 0) end
            local position = { position_type = 'text', base_sha = refs.base_sha, start_sha = refs.start_sha,
              head_sha = refs.head_sha, old_path = file.old_path, new_path = file.new_path }
            if row.old_line and row.new_line then position.old_line, position.new_line = row.old_line, row.new_line end
            position[row.side == 'LEFT' and 'old_line' or 'new_line'] = row.number
            if destination == 'Save draft' then
              return M.api(session.repo, remote, endpoint .. '/draft_notes', 'POST', { note = body, position = position })
            end
            return M.api(session.repo, remote, endpoint .. '/discussions', 'POST', { body = body, position = position })
            end, function() done(); ctx.notice(destination == 'Save draft' and 'Saved review draft' or 'Review comment posted') end)
          end
          ctx.select({ 'Save draft', 'Post now' }, 'Review comment', nil, publish)
        end)
      end
      view.map(pane, 'n', 'c', function() add(false) end, 'Comment on selected diff line')
      view.map(pane, 'n', 's', function() add(true) end, 'Suggest a change on the selected line')
      view.map(pane, 'n', 'v', function()
        local latest, path = read_progress(session, remote, number)
        local key = file_key(file)
        local viewing = not latest.viewed[key]
        local function update()
          local current = read_progress(session, remote, number)
          current.viewed[key] = viewing or nil
          write_progress(path, current)
          ctx.notice(viewing and 'Marked file as viewed' or 'Marked file as unviewed')
        end
        if not github then update(); return end
        ctx.run(session, function()
          local mutation = viewing and 'markFileAsViewed' or 'unmarkFileAsViewed'
          local graphql = ('mutation($id:ID!,$path:String!){%s(input:{pullRequestId:$id,path:$path}){pullRequest{id}}}'):format(mutation)
          local response = M.api(session.repo, remote, 'graphql', 'POST', { query = graphql, variables = { id = item.node_id, path = file.filename } })
          if response.errors then error(response.errors[1].message, 0) end
        end, update)
      end, 'Toggle viewed state for this file')
    end)
  end)
end

local function checkout(session, ctx, remote, item, worktree)
  local github = remote.provider == 'github'
  local number = request_id(remote, item)
  local target = github and item.head.sha or item.sha
  local ref = github and ('refs/pull/%d/head'):format(number) or ('refs/merge-requests/%d/head'):format(number)
  local function at(path)
    ctx.run(session, function()
      local endpoint = pulls(remote) .. '/' .. number
      local files = pages(session.repo, remote, endpoint .. (github and '/files' or '/diffs'))
      local annotations = {}
      for _, file in ipairs(files) do
        local name = file.filename or file.new_path
        annotations[name] = {}
        for _, row in ipairs(M.diff_rows(value(file.patch or file.diff, ''))) do
          if row.side == 'RIGHT' and row.hl == 'DiffAdd' then annotations[name][row.number] = {} end
        end
      end
      if github then
        for _, comment in ipairs(pages(session.repo, remote, endpoint .. '/comments')) do
          if comment.commit_id == target and comment.side == 'RIGHT' and value(comment.line) then
            local file = annotations[comment.path] or {}
            annotations[comment.path] = file
            file[comment.line] = file[comment.line] or {}
            table.insert(file[comment.line], (value(comment.user, {}).login or '') .. ': ' .. value(comment.body, ''))
          end
        end
      else
        for _, discussion in ipairs(pages(session.repo, remote, endpoint .. '/discussions')) do
          for _, note in ipairs(discussion.notes) do
            local position = value(note.position)
            if position and position.head_sha == target and value(position.new_line) then
              local file = annotations[position.new_path] or {}
              annotations[position.new_path] = file
              file[position.new_line] = file[position.new_line] or {}
              table.insert(file[position.new_line], (value(note.author, {}).username or '') .. ': ' .. value(note.body, ''))
            end
          end
        end
      end
      git.run(session.repo, { 'fetch', '--no-tags', '--no-write-fetch-head', '--', remote.name, ref })
      git.run(session.repo, { 'cat-file', '-e', target .. '^{commit}' })
      if worktree then
        git.run(session.repo, { 'worktree', 'add', '--detach', '--', path, target })
        local absolute = vim.fs.abspath(fs.join(session.repo.root, path))
        if path:match('^[/\\]') or path:match('^%a:[/\\]') then absolute = vim.fs.abspath(path) end
        local canonical = vim.uv.fs_realpath(absolute) or absolute
        checkouts[vim.fs.normalize(canonical)] = { oid = target, annotations = annotations, title = item.title }
        return canonical
      else
        git.run(session.repo, { 'switch', '-c', path, target })
        checkouts[vim.fs.normalize(session.repo.root)] = { oid = target, annotations = annotations, title = item.title }
      end
    end, function(root)
      if worktree then
        vim.cmd.tabnew()
        vim.api.nvim_cmd({ cmd = 'tcd', args = { root } }, {})
        require('git_workbench').open()
      else
        ctx.refresh(session)
      end
    end)
  end
  if worktree then
    ctx.input('Review worktree path', vim.fs.dirname(session.repo.root) .. '/review-' .. number, at)
  else
    ctx.input('Review branch name', 'review/' .. remote.provider .. '-' .. number, at)
  end
end

function M.render_source(session)
  local review = checkouts[vim.fs.normalize(session.repo.root)]
  if not review then return end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local name = vim.api.nvim_buf_get_name(buf)
      local path = name ~= '' and vim.fs.relpath(session.repo.root, name)
      if path then
        vim.api.nvim_buf_clear_namespace(buf, source_namespace, 0, -1)
        if session.snap.head.oid == review.oid and not session.snap.info[path] and not vim.bo[buf].modified then
          for line, comments in pairs(review.annotations[path] or {}) do
            if line > 0 and line <= vim.api.nvim_buf_line_count(buf) then
              local text = #comments > 0 and ('  ' .. #comments .. ' review comment' .. (#comments == 1 and '' or 's')) or nil
              vim.api.nvim_buf_set_extmark(buf, source_namespace, line - 1, 0, { sign_text = #comments > 0 and 'R' or '+',
                sign_hl_group = 'DiagnosticInfo', priority = 15, virt_text = text and { { text, 'Comment' } } or nil })
            end
          end
        end
      end
    end
  end
end

local function timeline(session, ctx, remote, number, endpoint)
  ctx.run(session, function()
    if remote.provider == 'github' then
      return pages(session.repo, remote, remote.prefix .. '/issues/' .. number .. '/timeline')
    end
    local flattened = {}
    for _, discussion in ipairs(pages(session.repo, remote, endpoint .. '/discussions')) do
      vim.list_extend(flattened, discussion.notes)
    end
    return flattened
  end, function(items)
    local lines = {}
    for _, item in ipairs(items) do
      local author = value(item.user, value(item.author, value(item.actor, {})))
      table.insert(lines, ('%s  %s  %s'):format(value(item.created_at, value(item.submitted_at, '')),
        author.login or author.username or '', value(item.event, value(item.type, item.state or ''))))
      if value(item.body) then table.insert(lines, item.body) end
      table.insert(lines, '')
    end
    ctx.content(session, 'review-timeline', table.concat(lines, '\n'), 'markdown')
  end)
end

local function review_item(session, ctx, remote, number)
  local github, endpoint = remote.provider == 'github', pulls(remote) .. '/' .. number
  ctx.run(session, function() return M.api(session.repo, remote, endpoint) end, function(item)
    local body = value(github and item.body or item.description, '')
    local pane = ctx.content(session, 'review', ('# %s\n\n%s  ·  %s\n\n%s'):format(item.title, item.state,
      value(github and item.html_url or item.web_url, ''), body), 'markdown')
    vim.wo[pane.win].winbar = 'Review  ·  d Diff  t Timeline  a Actions'
    view.map(pane, 'n', 'd', function() show_diff(session, ctx, remote, item, endpoint) end, 'Review changed files')
    view.map(pane, 'n', 't', function() timeline(session, ctx, remote, number, endpoint) end, 'Open review timeline')
    view.map(pane, 'n', 'a', function()
      local choices = { 'Open in browser', 'Checkout branch', 'Open in worktree', 'Comment', 'List commits', 'Publish draft review' }
      if github then choices[#choices + 1] = 'Manage draft comments' end
      if item.state == (github and 'open' or 'opened') then
        vim.list_extend(choices, { 'Approve', 'Merge', 'Close' })
        choices[#choices + 1] = github and 'Request changes' or 'Revoke approval'
      end
      ctx.select(choices, item.title, nil, function(choice)
        if choice == 'Open in browser' then
          vim.ui.open(github and item.html_url or item.web_url)
        elseif choice == 'Checkout branch' or choice == 'Open in worktree' then
          checkout(session, ctx, remote, item, choice == 'Open in worktree')
        elseif choice == 'List commits' then
          ctx.run(session, function() return pages(session.repo, remote, endpoint .. '/commits') end, function(commits)
            ctx.select(commits, 'Review commits', function(entry)
              return (entry.sha or entry.id):sub(1, 10) .. ' ' .. (entry.title or entry.commit.message:match('[^\r\n]+'))
            end, function(entry)
              ctx.run(session, function()
                local sha = entry.sha or entry.id
                if github then return M.api(session.repo, remote, remote.prefix .. '/commits/' .. sha).files end
                return pages(session.repo, remote, remote.prefix .. '/repository/commits/' .. sha .. '/diff')
              end, function(files)
                local patches = {}
                for _, file in ipairs(files) do
                  patches[#patches + 1] = (file.filename or file.new_path) .. '\n' .. value(file.patch or file.diff, '')
                end
                ctx.content(session, 'review-commit', table.concat(patches, '\n\n'), 'diff')
              end)
            end)
          end)
        elseif choice == 'Manage draft comments' then
          local progress, path = read_progress(session, remote, number)
          ctx.select(progress.drafts, 'Draft comments', function(draft) return draft.path .. '  ' .. draft.body:match('[^\r\n]+') end,
            function(draft)
              ctx.confirm('Delete the draft comment for ' .. draft.path .. '?', function()
                local current = read_progress(session, remote, number)
                for index, entry in ipairs(current.drafts) do
                  if vim.deep_equal(entry, draft) then table.remove(current.drafts, index); break end
                end
                write_progress(path, current)
              end)
            end)
        elseif choice == 'Publish draft review' then
          edit_body(session, ctx, 'publish-review', function(message, done)
            local function publish(outcome)
              ctx.run(session, function()
                if github then
                  local progress, path = read_progress(session, remote, number)
                  local comments = {}
                  for _, draft in ipairs(progress.drafts) do
                    if draft.commit ~= item.head.sha then error('A draft refers to an older commit. Review or delete it before publishing.', 0) end
                    comments[#comments + 1] = { path = draft.path, position = draft.position, body = draft.body }
                  end
                  M.api(session.repo, remote, endpoint .. '/reviews', 'POST', {
                    event = outcome, body = message, commit_id = item.head.sha, comments = #comments > 0 and comments or nil,
                  })
                  local current = read_progress(session, remote, number)
                  current.drafts = vim.tbl_filter(function(draft)
                    return not vim.iter(progress.drafts):any(function(submitted) return vim.deep_equal(draft, submitted) end)
                  end, current.drafts)
                  write_progress(path, current)
                else
                  M.api(session.repo, remote, endpoint .. '/draft_notes/bulk_publish', 'POST', { note = message })
                end
              end, function() done(); ctx.notice('Review published') end)
            end
            if github then ctx.select({ 'COMMENT', 'APPROVE', 'REQUEST_CHANGES' }, 'Review outcome', nil, publish) else publish() end
          end)
        elseif choice == 'Comment' or choice == 'Request changes' then
          edit_body(session, ctx, 'review-message', function(message, done)
            if vim.trim(message) == '' then error('Enter a review message.', 0) end
            ctx.run(session, function()
              if choice == 'Request changes' then
                return M.api(session.repo, remote, endpoint .. '/reviews', 'POST', { event = 'REQUEST_CHANGES', body = message })
              end
              local notes = github and remote.prefix .. '/issues/' .. number .. '/comments' or endpoint .. '/notes'
              return M.api(session.repo, remote, notes, 'POST', { body = message })
            end, function() done(); ctx.notice('Review message submitted') end)
          end)
        else
          local function publish(method)
            ctx.confirm(choice .. ' ' .. item.title .. '?', function()
              ctx.run(session, function()
                if choice == 'Merge' then
                  local data = github and { merge_method = method, sha = item.head.sha } or { sha = item.sha }
                  return M.api(session.repo, remote, endpoint .. '/merge', 'PUT', data)
                end
                if choice == 'Close' then
                  return M.api(session.repo, remote, endpoint, github and 'PATCH' or 'PUT',
                    github and { state = 'closed' } or { state_event = 'close' })
                end
                if github then return M.api(session.repo, remote, endpoint .. '/reviews', 'POST', { event = 'APPROVE' }) end
                return M.api(session.repo, remote, endpoint .. (choice == 'Approve' and '/approve' or '/unapprove'), 'POST',
                  choice == 'Approve' and { sha = item.sha } or nil)
              end, function(result)
                if choice == 'Merge' and result.merged == false then ctx.notice(value(result.message, 'Merge did not complete'), vim.log.levels.WARN) end
                review_item(session, ctx, remote, number)
              end)
            end)
          end
          if choice == 'Merge' and github then ctx.select({ 'merge', 'squash', 'rebase' }, 'Merge method', nil, publish) else publish() end
        end
      end)
    end, 'Review actions')
  end)
end

local function review_queue(session, ctx, remote)
  local github = remote.provider == 'github'
  ctx.select({ 'Open', 'Closed', 'All' }, 'Review state', nil, function(status)
    ctx.input('Filter title, author, label, assignee, or reviewer (optional)', '', function(needle)
      ctx.run(session, function()
        local filter = github and ({ Open = 'open', Closed = 'closed', All = 'all' })[status]
          or ({ Open = 'opened', Closed = 'closed', All = 'all' })[status]
        local queue = pages(session.repo, remote, pulls(remote) .. '?state=' .. filter)
        return vim.tbl_filter(function(item)
          local fields = { item.title, value(item.user, value(item.author, {})).login or value(item.author, {}).username or '' }
          for _, field in ipairs({ 'labels', 'assignees', 'requested_reviewers', 'reviewers' }) do
            for _, entry in ipairs(value(item[field], {})) do
              fields[#fields + 1] = type(entry) == 'string' and entry or entry.name or entry.login or entry.username or ''
            end
          end
          return table.concat(fields, ' '):lower():find(needle:lower(), 1, true) ~= nil
        end, queue)
      end, function(items)
        ctx.select(items, github and 'Pull requests' or 'Merge requests', function(item)
          return '#' .. request_id(remote, item) .. ' ' .. item.title
        end, function(item) review_item(session, ctx, remote, request_id(remote, item)) end)
      end)
    end)
  end)
end

function M.register(actions, ctx)
  actions.reviews = function(session) remotes(session, ctx, function(remote) review_queue(session, ctx, remote) end) end
  actions['review-comments'] = function(session)
    local review = checkouts[vim.fs.normalize(session.repo.root)]
    if not review or review.oid ~= session.snap.head.oid then error('Check out the review from its actions menu first.', 0) end
    local buf = vim.api.nvim_win_get_buf(session.anchor)
    local path = vim.fs.relpath(session.repo.root, vim.api.nvim_buf_get_name(buf))
    local line = vim.api.nvim_win_get_cursor(session.anchor)[1]
    local comments = review.annotations[path] and review.annotations[path][line]
    if not comments or #comments == 0 then ctx.notice('No review comments on this line.'); return end
    ctx.content(session, 'source-review-comments', table.concat(comments, '\n\n'), 'markdown')
  end
  actions['create-review'] = function(session)
    remotes(session, ctx, function(remote)
      ctx.run(session, function()
        local head = git.head(session.repo)
        local repository = M.api(session.repo, remote, remote.prefix)
        return { branch = head.ref:match('^refs/heads/(.+)$'), target = value(repository.default_branch, 'main') }
      end, function(current)
        ctx.input('Source branch (push it first)', current.branch, function(source)
          ctx.input('Target branch', current.target, function(target)
            ctx.input('Review title', '', function(title)
              if title == '' then error('Enter a title.', 0) end
              edit_body(session, ctx, 'create-review', function(message, done)
                ctx.run(session, function()
                  local fields = remote.provider == 'github' and { head = source, base = target, title = title, body = message }
                    or { source_branch = source, target_branch = target, title = title, description = message }
                  return M.api(session.repo, remote, pulls(remote), 'POST', fields)
                end, function(item) done(); review_item(session, ctx, remote, request_id(remote, item)) end)
              end)
            end)
          end)
        end)
      end)
    end)
  end
  actions['open-remote'] = function(session)
    remotes(session, ctx, function(remote)
      local row = ctx.current_row(session)
      local buf = vim.api.nvim_win_is_valid(session.anchor) and vim.api.nvim_win_get_buf(session.anchor) or 0
      local path = row and row.file and row.file.path or vim.fs.relpath(session.repo.root, vim.api.nvim_buf_get_name(buf))
      if not path or path == '' then vim.ui.open(remote.url); return end
      ctx.run(session, function() return git.head(session.repo) end, function(head)
        if not head.oid then vim.ui.open(remote.url); return end
        local encoded = vim.tbl_map(encode, vim.split(path, '/', { plain = true }))
        local route = remote.provider == 'github' and '/blob/' or '/-/blob/'
        vim.ui.open(remote.url .. route .. head.oid .. '/' .. table.concat(encoded, '/'))
      end)
    end)
  end
  actions['share-repository'] = function(session)
    local hosts = {
      { host = 'github.com', provider = 'github' }, { host = 'gitlab.com', provider = 'gitlab' },
    }
    for hostname, entry in pairs(ctx.config().review_hosts or {}) do
      hosts[#hosts + 1] = type(entry) == 'table' and { host = entry.hostname or hostname, provider = entry.provider }
        or { host = hostname, provider = entry }
    end
    ctx.select(hosts, 'Create a hosted repository on', function(item) return item.host end, function(remote)
      ctx.input('Repository name', vim.fs.basename(session.repo.root), function(name)
        if not name:match('^[%w_.-]+$') or name == '.' or name == '..' then error('Enter a hosted repository name.', 0) end
        ctx.input('Owner or group (blank for personal namespace)', '', function(owner)
          ctx.select({ 'private', 'public' }, 'Repository visibility', nil, function(visibility)
            ctx.select({ 'HTTPS', 'SSH' }, 'Git remote protocol', nil, function(protocol)
              ctx.input('Local remote name', 'origin', function(local_name)
                local label = (owner ~= '' and owner .. '/' or '') .. name
                ctx.confirm('Create ' .. visibility .. ' repository ' .. label .. ' on ' .. remote.host .. '?', function()
                  ctx.run(session, function()
                    if vim.tbl_contains(require('git_workbench.push').remotes(session.repo), local_name) then
                      error('A remote named ' .. local_name .. ' already exists.', 0)
                    end
                    git.run(session.repo, { 'check-ref-format', 'refs/remotes/' .. local_name .. '/check' })
                    local endpoint, data = 'user/repos', { name = name, private = visibility == 'private' }
                    if remote.provider == 'github' then
                      if owner ~= '' then endpoint = 'orgs/' .. encode(owner) .. '/repos' end
                    else
                      endpoint, data = 'projects', { name = name, path = name, visibility = visibility }
                      if owner ~= '' then data.namespace_id = M.api(session.repo, remote, 'namespaces/' .. encode(owner)).id end
                    end
                    local project = M.api(session.repo, remote, endpoint, 'POST', data)
                    local url = protocol == 'SSH' and (project.ssh_url or project.ssh_url_to_repo)
                      or project.clone_url or project.http_url_to_repo
                    if not url then error('The provider created the repository without returning a clone URL.', 0) end
                    local _, added = git.run(session.repo, { 'remote', 'add', '--', local_name, url }, { allow_failure = true })
                    return { url = url, error = added.code ~= 0 and git.error(added) or nil }
                  end, function(result)
                    if result.error then
                      ctx.notice('Created ' .. result.url .. '. Adding the remote failed: ' .. result.error, vim.log.levels.WARN)
                      return
                    end
                    ctx.run(session, function()
                      local target = require('git_workbench.push').target(session.repo)
                      target.remote, target.track = local_name, true
                      return git.head(session.repo).oid and target or nil
                    end, function(target)
                      if target then ctx.push(session, target) else ctx.notice('Repository created and remote added.') end
                    end)
                  end)
                end)
              end)
            end)
          end)
        end)
      end)
    end)
  end
end

return M
