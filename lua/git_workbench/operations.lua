local checkout = require('git_workbench.checkout')
local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local push = require('git_workbench.push')
local snapshot = require('git_workbench.snapshot')
local view = require('git_workbench.view')
local M = {}

local function command(ctx, session, args, done, done_on_error)
  ctx.run(session, function()
    local _, result = git.run(session.repo, args, { allow_failure = true })
    return result
  end, function(result)
    if result.code ~= 0 then
      ctx.notice(git.error(result), vim.log.levels.ERROR)
    else
      local message = vim.trim(result.stdout or '')
      if message ~= '' then ctx.notice(message) end
    end
    if done and (result.code == 0 or done_on_error) then done(result); return end
    if session.snap then ctx.refresh(session) end
  end)
end

local function rollback(ctx, session, files)
  local reviewed = session.snap
  local names, paths = {}, {}
  for _, file in ipairs(files) do
    local name = view.display(file.path)
    if file.old_path then
      name = view.display(file.old_path) .. ' -> ' .. name
      paths[file.old_path] = true
    end
    names[#names + 1], paths[file.path] = name, true
  end

  view.pick({ 'Cancel', 'Confirm rollback' }, ' Rollback tracked files ', function(index)
    if index ~= 2 then return end
    ctx.run(session, function()
      local current = snapshot.read(session.repo, { previous = reviewed, max_diff_bytes = reviewed.max_diff_bytes })
      if not vim.deep_equal(current.head, reviewed.head) then
        error('HEAD changed. Refresh and review the files before rolling back.', 0)
      end
      for path in pairs(paths) do
        local buf = vim.fn.bufnr(fs.join(session.repo.root, path))
        if buf ~= -1 and vim.bo[buf].modified then
          error('Save or discard unsaved buffer changes before rolling back: ' .. view.display(path), 0)
        end
        if not git.same(current.work[path], reviewed.work[path])
          or not git.same(current.staged[path], reviewed.staged[path])
          or not vim.deep_equal(current.conflicts[path], reviewed.conflicts[path]) then
          error('File changed. Refresh and review it before rolling back: ' .. view.display(path), 0)
        end
      end
      git.run(session.repo, { 'restore', '--source=HEAD', '--staged', '--worktree',
        '--pathspec-from-file=-', '--pathspec-file-nul' }, { stdin = table.concat(vim.tbl_keys(paths), '\0') .. '\0' })
    end, function()
      for path in pairs(paths) do
        local buf = vim.fn.bufnr(fs.join(session.repo.root, path))
        if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
          vim.cmd.checktime({ args = { tostring(buf) } })
        end
      end
      ctx.refresh(session)
    end, false, true)
  end, { numbered = true, details = vim.list_extend({ 'Discard staged and unstaged edits in:' }, names) })
end

local function terminal(ctx, session, args, env)
  if session.busy then error('A Git operation is already running.', 0) end
  vim.cmd('botright new')
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].bufhidden = 'hide'
  local function close_terminal()
    vim.cmd.stopinsert()
    if vim.fn.winnr('$') == 1 then
      vim.cmd('hide enew')
    else
      vim.api.nvim_win_hide(0)
    end
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].bufhidden == 'wipe' and #vim.fn.win_findbuf(buf) == 0 then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end
  local close_map = { buffer = buf, desc = 'Close Git Workbench terminal' }
  local argv = { git.executable, '--literal-pathspecs' }
  vim.list_extend(argv, args)
  session.busy = true
  local job = vim.fn.jobstart(argv, { cwd = session.repo.root, term = true, env = env, on_exit = function()
    vim.schedule(function()
      session.busy = false
      if vim.api.nvim_buf_is_valid(buf) then
        if #vim.fn.win_findbuf(buf) == 0 then
          vim.api.nvim_buf_delete(buf, { force = true })
        else
          vim.bo[buf].bufhidden = 'wipe'
          vim.keymap.set('t', 'q', close_terminal, close_map)
          if vim.api.nvim_get_current_buf() == buf then vim.cmd.stopinsert() end
        end
      end
      if session.snap then ctx.refresh(session) end
    end)
  end })
  if job < 1 then
    session.busy = false
    vim.api.nvim_buf_delete(buf, { force = true })
    error('Could not start Git in the terminal.', 0)
  end
  vim.bo[buf].buflisted = false
  vim.keymap.set('n', 'q', close_terminal, close_map)
  vim.cmd.startinsert()
end

local function choose_ref(ctx, session, prompt, callback, extra)
  ctx.run(session, function()
    local refs = git.run(session.repo, { 'for-each-ref', '--format=%(refname)%00%(refname:short)%00%(HEAD)%00%(upstream:short)',
      'refs/heads', 'refs/remotes', 'refs/tags' })
    local items = {}
    for _, line in ipairs(vim.split(refs, '\n', { trimempty = true })) do
      local fields = vim.split(line, '\0', { plain = true })
      if not fields[1]:match('^refs/remotes/.+/HEAD$') then
        items[#items + 1] = { ref = fields[1], name = fields[2], current = fields[3] == '*', upstream = fields[4] }
      end
    end
    return items
  end, function(items)
    local function format(item)
      if item.action then return item.action end
      local kind = item.ref:match('^refs/heads/') and 'Local'
        or (item.ref:match('^refs/remotes/') and 'Remote' or 'Tag')
      return ('%s%s  [%s]'):format(item.current and '* ' or '', item.name, kind)
        .. (item.upstream ~= '' and (' -> ' .. item.upstream) or '')
    end

    vim.list_extend(items, extra or {})
    local ok, pickers = pcall(require, 'telescope.pickers')
    if not ok then ctx.select(items, prompt, format, callback); return end
    local finders, sorters = require('telescope.finders'), require('telescope.sorters')
    local actions, state = require('telescope.actions'), require('telescope.actions.state')
    pickers.new({ file_ignore_patterns = {} }, {
      prompt_title = prompt,
      finder = finders.new_table({
        results = items,
        entry_maker = function(item)
          local label = format(item)
          return { value = item, display = label, ordinal = label }
        end,
      }),
      sorter = sorters.get_generic_fuzzy_sorter(),
      attach_mappings = function(prompt_buf)
        actions.select_default:replace(function()
          local selected = state.get_selected_entry()
          actions.close(prompt_buf)
          if selected then vim.schedule(function() callback(selected.value) end) end
        end)
        return true
      end,
    }):find()
  end, false, true)
end

local function checkout_ref(ctx, session, ref, done)
  local repo = session.repo
  local options = { 'switch', '--no-overwrite-ignore' }
  local local_name = ref.ref:match('^refs/heads/(.+)$')
  if local_name then
    options[#options + 1] = '--no-guess'
  elseif ref.ref:match('^refs/remotes/') then
    options[#options + 1] = '--track'
  else
    options[#options + 1] = '--detach'
  end
  vim.list_extend(options, { '--', local_name or ref.ref })

  local function finish(outcome)
    vim.cmd.checktime()
    if done then done(outcome.head.ref) end
    if outcome.result.code ~= 0 then
      ctx.notice(git.error(outcome.result), vim.log.levels.ERROR)
    else
      ctx.notice('Checked out ' .. ref.name)
    end
    if outcome.warning then ctx.notice(outcome.warning, vim.log.levels.WARN) end
    ctx.refresh(session, outcome.conflicts and function() ctx.resolve(session) end or nil)
  end

  ctx.run(session, function() return checkout.switch(repo, options) end, function(outcome)
    if not outcome.blocked then finish(outcome); return end
    local details = vim.split(git.error(outcome.result), '\n', { trimempty = true })
    view.pick({ 'Cancel', 'Smart Checkout', 'Force Checkout' }, ' Checkout ' .. ref.name .. ' ', function(index)
      if index == 1 then return end
      local function run_checkout()
        ctx.run(session, function()
          local current = checkout.switch(repo, options, outcome.head)
          if not current.blocked then return current end
          if index == 2 then return checkout.smart(repo, options, current.head, ref.name) end
          if git.error(current.result) ~= git.error(outcome.result) then
            error('The files blocking checkout changed. Try the checkout again.', 0)
          end
          local force = vim.list_extend({ 'switch', '--discard-changes' }, vim.list_slice(options, 2))
          return checkout.switch(repo, force, current.head)
        end, finish, false, true)
      end
      if index == 3 then
        ctx.confirm('Discard local changes and check out ' .. ref.name .. '?', run_checkout)
      else
        run_checkout()
      end
    end, { numbered = true, details = details })
  end, false, true)
end

local function git_transition(ctx, session, ref, action, done)
  if action == 'Switch' or action == 'Checkout' then
    checkout_ref(ctx, session, ref, done)
  elseif action == 'Merge' or action == 'Rebase' then
    ctx.confirm(action .. ' against ' .. ref.name .. '?', function()
      command(ctx, session, action == 'Merge' and { 'merge', '--no-edit', '--', ref.ref } or { 'rebase', '--', ref.ref })
    end)
  else
    command(ctx, session, { action:lower(), ref.ref })
  end
end

local function recent_branches(ctx, session)
  ctx.run(session, function()
    local output = git.run(session.repo, { 'for-each-ref', '--format=%(refname)%00%(HEAD)', 'refs/heads' })
    local items, names, by_ref = {}, {}, {}
    for _, line in ipairs(vim.split(output, '\n', { trimempty = true })) do
      local ref, head = unpack(vim.split(line, '\0', { plain = true }))
      local item = { ref = ref, name = ref:sub(#'refs/heads/' + 1), current = head == '*' }
      items[#items + 1], names[#names + 1], by_ref[ref] = item, ref, item
    end
    if #items == 0 then return items end

    -- Use full ref names so a similarly named branch or tag cannot change the lookup.
    local logs = git.records(git.run(session.repo, {
      'log', '--walk-reflogs', '--stdin', '--date=unix', '--no-notes', '--no-show-signature',
      '--format=%gD%x00%gs', '-z', '--',
    }, { stdin = table.concat(names, '\n') .. '\n' }))
    for i = 1, #logs, 2 do
      local ref, timestamp = logs[i]:match('^(.*)@{(%-?%d+)}$')
      local item = by_ref[ref]
      if item and not item.created then
        local event = (logs[i + 1] or ''):lower()
        if vim.startswith(event, 'branch: created from ') or vim.startswith(event, 'branch: copied ')
          or vim.startswith(event, 'commit (initial): ') or vim.startswith(event, 'clone: from ') then
          item.created = tonumber(timestamp)
        end
      end
    end

    table.sort(items, function(a, b)
      local first, second = a.created or -math.huge, b.created or -math.huge
      if first == second then return a.name < b.name end
      return first > second
    end)

    return items
  end, function(items)
    local pane = view.open(session, 'recent-branches', 'right', session.anchor)
    local function render()
      local rows = { { text = 'Recent local branches  ·  Enter Switch', hl = 'Title' } }
      if #items == 0 then rows[#rows + 1] = { text = 'No local branches yet.', hl = 'Comment' } end
      for _, item in ipairs(items) do
        local date = item.created and os.date('%Y-%m-%d %H:%M:%S', item.created) or 'Creation date unknown'
        rows[#rows + 1] = { key = item.ref, branch = item,
          text = ('%s %s  %s'):format(item.current and '*' or ' ', date, view.display(item.name)) }
      end
      view.rows(pane, rows)
    end
    local function update_current_branch(ref)
      for _, item in ipairs(items) do item.current = item.ref == ref end
      if vim.api.nvim_buf_is_valid(pane.buf) then render() end
    end
    view.map(pane, 'n', '<CR>', function()
      local row = view.row(pane)
      if not row or not row.branch then return end
      git_transition(ctx, session, row.branch, 'Switch', update_current_branch)
    end, 'Switch to selected local branch')
    render()
  end)
end

local function branches(ctx, session)
  choose_ref(ctx, session, 'Branches and tags', function(ref)
    if ref.action == 'Create branch' or ref.action == 'Create tag' then
      ctx.input(ref.action .. ' name', nil, function(name)
        ctx.input('Start point', 'HEAD', function(start)
          local verb = ref.action == 'Create branch' and 'branch' or 'tag'
          command(ctx, session, { verb, '--', name, start })
        end)
      end)
      return
    elseif ref.action == 'Compare refs' then
      choose_ref(ctx, session, 'Choose a ref', function(first)
        choose_ref(ctx, session, 'Compare with', function(other)
          ctx.run(session, function() return git.run(session.repo, { 'diff', '--no-color', first.ref, other.ref, '--' }) end,
            function(text) ctx.content(session, 'ref-comparison', text, 'diff') end)
        end)
      end)
      return
    end
    local options = { 'Checkout', 'Merge', 'Rebase', 'Compare with HEAD' }
    if ref.ref:match('^refs/heads/') then vim.list_extend(options, { 'Rename', 'Delete', 'Set upstream', 'Push' }) end
    if ref.ref:match('^refs/tags/') then options[#options + 1] = 'Delete tag' end
    ctx.select(options, ref.name, nil, function(action)
      if action == 'Push' then
        ctx.run(session, function() return push.target(session.repo, ref.ref) end,
          function(target) ctx.push(session, target) end)
      elseif action == 'Compare with HEAD' then
        ctx.run(session, function() return git.run(session.repo, { 'diff', '--no-color', ref.ref, 'HEAD', '--' }) end,
          function(text) ctx.content(session, 'ref-comparison', text, 'diff') end)
      elseif action == 'Rename' then
        ctx.input('New branch name', ref.name, function(name) command(ctx, session, { 'branch', '-m', '--', ref.name, name }) end)
      elseif action == 'Delete' or action == 'Delete tag' then
        ctx.confirm(action .. ' ' .. ref.name .. '?', function()
          command(ctx, session, { action == 'Delete' and 'branch' or 'tag', '-d', '--', ref.name })
        end)
      elseif action == 'Set upstream' then
        choose_ref(ctx, session, 'New upstream', function(other)
          command(ctx, session, { 'branch', '--set-upstream-to=' .. other.name, '--', ref.name })
        end)
      else
        git_transition(ctx, session, ref, action)
      end
    end)
  end, { { action = 'Create branch' }, { action = 'Create tag' }, { action = 'Compare refs' } })
end

local function remotes(ctx, session)
  ctx.run(session, function() return require('git_workbench.push').remotes(session.repo) end, function(items)
    items[#items + 1] = 'Add remote…'
    ctx.select(items, 'Git remotes', nil, function(remote)
      if remote == 'Add remote…' then
        ctx.input('Remote name', nil, function(name)
          ctx.input('Remote URL', nil, function(url) command(ctx, session, { 'remote', 'add', '--', name, url }) end)
        end)
        return
      end
      ctx.select({ 'Fetch', 'Fetch and prune', 'Inspect', 'Set URL', 'Set push URL', 'Rename', 'Remove' }, remote, nil, function(action)
        if action == 'Fetch' or action == 'Fetch and prune' then
          local args = { 'fetch' }
          if action == 'Fetch and prune' then args[#args + 1] = '--prune' end
          vim.list_extend(args, { '--', remote })
          command(ctx, session, args)
        elseif action == 'Inspect' then
          ctx.run(session, function() return git.run(session.repo, { 'remote', 'show', '-n', '--', remote }) end,
            function(output) ctx.content(session, 'remote-description', output) end)
        elseif action == 'Set URL' or action == 'Set push URL' then
          ctx.input('New URL', nil, function(url)
            local args = { 'remote', 'set-url' }
            if action == 'Set push URL' then args[#args + 1] = '--push' end
            vim.list_extend(args, { '--', remote, url })
            command(ctx, session, args)
          end)
        elseif action == 'Rename' then
          ctx.input('New remote name', remote, function(name) command(ctx, session, { 'remote', 'rename', '--', remote, name }) end)
        else
          ctx.confirm('Remove remote ' .. remote .. '?', function() command(ctx, session, { 'remote', 'remove', '--', remote }) end)
        end
      end)
    end)
  end)
end

local function worktrees(ctx, session)
  ctx.run(session, function()
    local items, current = { { label = 'Add worktree…' } }, nil
    for _, item in ipairs(git.records(git.run(session.repo, { 'worktree', 'list', '--porcelain', '-z' }))) do
      local key, value = item:match('^(%S+) (.*)$')
      if key == 'worktree' then
        current = { path = value, label = value }
        items[#items + 1] = current
      elseif key == 'branch' and current then
        current.label = current.path .. '  ·  ' .. value:gsub('^refs/heads/', '')
      end
    end
    return items
  end, function(items)
    ctx.select(items, 'Git worktrees', function(item) return item.label end, function(item)
      if not item.path then
        ctx.input('New worktree path', nil, function(path)
          ctx.input('Branch or revision', 'HEAD', function(ref)
            ctx.input('New branch name (blank for existing branch or detached HEAD)', '', function(name)
              local args = { 'worktree', 'add' }
              if name ~= '' then vim.list_extend(args, { '-b', name }) end
              vim.list_extend(args, { '--', path, ref })
              command(ctx, session, args)
            end)
          end)
        end)
        return
      end
      ctx.select({ 'Open in tab', 'Lock', 'Unlock', 'Remove' }, item.label, nil, function(action)
        if action == 'Open in tab' then
          vim.cmd.tabnew()
          vim.api.nvim_cmd({ cmd = 'tcd', args = { item.path } }, {})
          require('git_workbench').open()
        elseif action == 'Remove' then
          ctx.confirm('Remove worktree ' .. item.path .. '?', function() command(ctx, session, { 'worktree', 'remove', '--', item.path }) end)
        else
          command(ctx, session, { 'worktree', action:lower(), '--', item.path })
        end
      end)
    end)
  end)
end

local function stash(ctx, session)
  ctx.run(session, function()
    local result = { { title = 'Create stash…' } }
    local records = git.records(git.run(session.repo, { 'stash', 'list', '-z', '--format=%gd%x00%gs' }))
    for index = 1, #records, 2 do result[#result + 1] = { ref = records[index], title = records[index + 1] } end
    return result
  end, function(items)
    ctx.select(items, 'Git stashes', function(item) return (item.ref and item.ref .. ' ' or '') .. item.title end, function(item)
      if not item.ref then
        ctx.input('Stash message', '', function(message)
          ctx.select({ 'Tracked files', 'Include unversioned files', 'Keep staged files' }, 'Stash changes', nil, function(mode)
            local args = { 'stash', 'push', '-m', message }
            if mode == 'Include unversioned files' then args[#args + 1] = '-u' end
            if mode == 'Keep staged files' then args[#args + 1] = '--keep-index' end
            command(ctx, session, args)
          end)
        end)
        return
      end
      ctx.select({ 'Show diff', 'Apply', 'Apply and restore staging', 'Pop', 'Drop' }, item.title, nil, function(action)
        if action == 'Show diff' then
          ctx.run(session, function() return git.run(session.repo, { 'stash', 'show', '--patch', '--include-untracked', item.ref }) end,
            function(text) ctx.content(session, 'stash-diff', text, 'diff') end)
        elseif action == 'Drop' then
          ctx.confirm('Drop ' .. item.ref .. '?', function() command(ctx, session, { 'stash', 'drop', item.ref }) end)
        else
          local args = { 'stash', action == 'Pop' and 'pop' or 'apply' }
          if action == 'Apply and restore staging' then args[#args + 1] = '--index' end
          args[#args + 1] = item.ref
          command(ctx, session, args)
        end
      end)
    end)
  end)
end

local function resolve_file(ctx, session, file)
  local selected = fs.join(session.repo.root, file.path)
  ctx.run(session, function()
    local versions = {}
    for index, entry in pairs(file.conflict) do
      if entry.mode ~= '160000' then versions[index] = git.run(session.repo, { 'cat-file', 'blob', entry.oid }) end
    end
    return versions
  end, function(versions)
    vim.cmd.tabnew()
    local original = vim.api.nvim_get_current_win()
    local panes = {}
    for _, choice in ipairs({ { 'Current', versions[2] }, { 'Base', versions[1] }, { 'Incoming', versions[3] } }) do
      local pane = view.open(session, 'resolve-' .. choice[1] .. '-' .. vim.api.nvim_get_current_tabpage(), 'right', panes[#panes] or original)
      panes[#panes + 1] = pane.win
      view.text(pane, choice[2] or '')
      vim.wo[pane.win].winbar = choice[1] .. (choice[2] and '' or ' (deleted)')
      vim.cmd.diffthis()
    end
    vim.api.nvim_set_current_win(original)
    vim.api.nvim_cmd({ cmd = 'edit', args = { selected } }, {})
    local result_buf = vim.api.nvim_get_current_buf()
    vim.cmd.diffthis()
    vim.wo[original].winbar = 'Merge result  ·  g? Resolve'
    vim.keymap.set('n', 'g?', function()
      ctx.select({ 'Stage resolved file', 'Take current version', 'Take incoming version', 'Resolve as deleted' },
        'Resolve ' .. view.display(file.path), nil, function(action)
          if action == 'Stage resolved file' then
            if vim.bo[result_buf].modified then ctx.notice('Save the resolved file first.', vim.log.levels.WARN); return end
            local bytes = fs.read(selected) or ''
            if bytes:match('^<<<<<<< ') or bytes:find('\n<<<<<<< ', 1, true) then
              ctx.notice('The result still contains conflict markers.', vim.log.levels.WARN); return
            end
            command(ctx, session, { 'add', '--', file.path })
          else
            ctx.confirm(action .. ' for ' .. view.display(file.path) .. '?', function()
              if vim.bo[result_buf].modified then ctx.notice('Save or discard the buffer edits first.', vim.log.levels.WARN); return end
              ctx.run(session, function()
                if action == 'Resolve as deleted' then git.run(session.repo, { 'rm', '--', file.path }); return end
                local side = action == 'Take current version' and '--ours' or '--theirs'
                git.run(session.repo, { 'checkout', side, '--', file.path })
                git.run(session.repo, { 'add', '--', file.path })
              end, function() vim.cmd.checktime(); ctx.refresh(session) end)
            end)
          end
        end)
    end, { buffer = result_buf, desc = 'Git Workbench conflict actions' })
  end)
end

function M.register(actions, ctx)
  ctx.command = function(session, args, done) command(ctx, session, args, done) end
  ctx.terminal = function(session, args) terminal(ctx, session, args) end
  actions.init = function(session)
    ctx.input('Git repository directory', session.repo.root, function(path)
      command(ctx, session, { 'init', '--', path }, function() ctx.notice('Initialized Git repository in ' .. path) end)
    end)
  end
  actions.clone = function(session)
    ctx.input('Repository URL', nil, function(url)
      ctx.input('Destination (blank for Git default)', '', function(destination)
        local args = { 'clone', '--', url }
        if destination ~= '' then args[#args + 1] = destination end
        terminal(ctx, session, args)
      end)
    end)
  end
  actions['push-terminal'] = function(session, target)
    if not target then
      ctx.run(session, function() return push.target(session.repo) end,
        function(resolved) actions['push-terminal'](session, resolved) end)
      return
    end
    local branch = target.source:match('^refs/heads/(.+)$')
    if not branch or not target.remote or not target.branch or target.through then
      error('Select a local source branch and a remote destination to push.', 0)
    end
    local prompt = ('Push %s to %s/%s in terminal?'):format(branch, target.remote, target.branch)
    ctx.select({ 'Cancel', 'Push in terminal', 'Push in terminal and set upstream' }, prompt, nil, function(choice)
      if choice == 'Cancel' then return end
      local args = push.command('--no-force')
      if target.track or choice == 'Push in terminal and set upstream' then
        args[#args + 1] = '--set-upstream'
      end
      if target.tags == 'all' then args[#args + 1] = '--tags' end
      if target.tags == 'follow' then args[#args + 1] = '--follow-tags' end
      vim.list_extend(args, { '--', target.remote, target.source .. ':refs/heads/' .. target.branch })
      terminal(ctx, session, args, { GIT_TERMINAL_PROMPT = '1' })
    end)
  end
  actions.branches = function(session) branches(ctx, session) end
  actions['recent-branches'] = function(session) recent_branches(ctx, session) end
  actions.remotes = function(session) remotes(ctx, session) end
  actions.worktrees = function(session) worktrees(ctx, session) end
  actions.stash = function(session) stash(ctx, session) end
  actions.fetch = function(session) command(ctx, session, { 'fetch', '--all' }) end
  actions.pull = function(session)
    ctx.select({ 'Fast-forward only', 'Merge', 'Rebase' }, 'Update from upstream', nil, function(mode)
      command(ctx, session, { 'pull', ({ ['Fast-forward only'] = '--ff-only', Merge = '--no-rebase', Rebase = '--rebase' })[mode] })
    end)
  end
  actions.submodules = function(session)
    ctx.select({ 'Status', 'Initialize and update', 'Sync URLs', 'Add' }, 'Git submodules', nil, function(choice)
      if choice == 'Add' then
        ctx.input('Submodule URL', nil, function(url)
          ctx.input('Submodule path', nil, function(path) command(ctx, session, { 'submodule', 'add', '--', url, path }) end)
        end)
      else
        command(ctx, session, ({ Status = { 'submodule', 'status', '--recursive' },
          ['Initialize and update'] = { 'submodule', 'update', '--init', '--recursive' },
          ['Sync URLs'] = { 'submodule', 'sync', '--recursive' } })[choice])
      end
    end)
  end
  ctx.resolve = function(session) actions.resolve(session) end
  actions.resolve = function(session, file)
    if file then resolve_file(ctx, session, file); return end
    local files = vim.tbl_filter(function(item) return item.conflict ~= nil end, session.snap.files)
    ctx.select(files, 'Resolve conflicts', function(item) return view.display(item.path) end, function(item) resolve_file(ctx, session, item) end)
  end
  actions['operation-state'] = function(session)
    local kind = git.operation(session.repo)
    local operation = ({ MERGE_HEAD = 'merge', CHERRY_PICK_HEAD = 'cherry-pick', REVERT_HEAD = 'revert',
      ['rebase-merge'] = 'rebase', ['rebase-apply'] = 'rebase' })[kind]
    if not operation then ctx.notice('There is no merge, rebase, cherry-pick, or revert in progress.'); return end
    local options = { '--continue', '--abort' }
    if operation ~= 'merge' then options[#options + 1] = '--skip' end
    ctx.select(options, operation, nil, function(choice)
      if choice == '--continue' then terminal(ctx, session, { operation, choice })
      else ctx.confirm(operation .. ' ' .. choice .. '?', function() command(ctx, session, { operation, choice }) end) end
    end)
  end
  actions['rebase-interactive'] = function(session)
    choose_ref(ctx, session, 'Interactive rebase onto', function(ref) terminal(ctx, session, { 'rebase', '-i', ref.ref }) end)
  end
  actions.rollback = function(session)
    local row = ctx.current_row(session)
    local file = row and row.file
    if not file or file.untracked or file.problem then error('Choose a tracked changed file to roll back.', 0) end
    rollback(ctx, session, { file })
  end
  actions['rollback-checked'] = function(session)
    local files = {}
    for _, file in ipairs(session.snap.files) do
      if not file.untracked and not file.problem then
        local checked = 0
        for _, atom in ipairs(file.atoms) do
          if atom.checked then checked = checked + 1 end
        end
        if checked == #file.atoms and checked > 0 then
          files[#files + 1] = file
        elseif checked > 0 then
          error('Fully check or uncheck this file before rolling back checked files: ' .. view.display(file.path), 0)
        end
      end
    end
    if #files == 0 then error('Check the tracked files you want to roll back in the Changes panel.', 0) end
    rollback(ctx, session, files)
  end
  require('git_workbench.history').register(actions, ctx)
  require('git_workbench.shelf').register(actions, ctx)
  require('git_workbench.review').register(actions, ctx)
  require('git_workbench.projects').register(actions, ctx)
end

return M
