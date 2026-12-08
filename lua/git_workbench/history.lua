local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local view = require('git_workbench.view')
local M = {}

local function display_log(session, ctx, filters)
  ctx.run(session, function()
    local args = { 'log', '--topo-order', '--date=short', '-z', '--format=%H%x00%P%x00%ad%x00%an%x00%D%x00%s', '-n', tostring(filters.limit or 200) }
    if filters.text and filters.text ~= '' then args[#args + 1] = '--grep=' .. filters.text end
    if filters.author and filters.author ~= '' then args[#args + 1] = '--author=' .. filters.author end
    if filters.ref and filters.ref ~= '' then
      args[#args + 1] = git.line(git.run(session.repo, { 'rev-parse', '--verify', '--end-of-options', filters.ref .. '^{commit}' }))
    else
      args[#args + 1] = '--all'
    end
    args[#args + 1] = '--'
    if filters.path and filters.path ~= '' then args[#args + 1] = filters.path end
    return git.records(git.run(session.repo, args))
  end, function(records)
    local pane = view.open(session, 'history', 'right', session.anchor)
    local rows = { { text = 'Git Log  ·  Enter Details  f Filter  m Actions', hl = 'Title' } }
    local lanes = {}
    for i = 1, #records, 6 do
      local oid, parents, date, author, refs, subject = unpack(records, i, i + 5)
      local lane = vim.fn.index(lanes, oid) + 1
      if lane == 0 then lane = #lanes + 1; lanes[lane] = oid end
      local graph = {}
      for column = 1, #lanes do graph[column] = column == lane and '●' or '│' end
      table.remove(lanes, lane)
      local parent_list = vim.split(parents, ' ', { trimempty = true })
      for j = #parent_list, 1, -1 do
        local parent = parent_list[j]
        if not vim.tbl_contains(lanes, parent) then table.insert(lanes, lane, parent) end
      end
      local flags = refs ~= '' and ' [' .. refs .. ']' or ''
      rows[#rows + 1] = { key = oid, oid = oid, text = table.concat(graph, ' ') .. ' ' .. oid:sub(1, 9)
        .. ' ' .. date .. ' ' .. view.display(subject .. flags .. '  ·  ' .. author) }
    end
    view.rows(pane, rows)
    local function details()
      local row = view.row(pane)
      if not row or not row.oid then return end
      ctx.run(session, function()
        return git.run(session.repo, { 'show', '--no-color', '--format=fuller', '--stat', '--patch', row.oid })
      end, function(text) ctx.content(session, 'commit-detail', text, 'diff') end)
    end
    view.map(pane, 'n', '<CR>', details, 'Review commit diff')
    view.map(pane, 'n', 'f', function()
      ctx.select({ 'Message', 'Author', 'Ref', 'Path', 'More commits', 'Clear filters' }, 'Log filter', nil, function(choice)
        if choice == 'Clear filters' then display_log(session, ctx, {}); return end
        if choice == 'More commits' then filters.limit = (filters.limit or 200) + 200; display_log(session, ctx, filters); return end
        local key = ({ Message = 'text', Author = 'author', Ref = 'ref', Path = 'path' })[choice]
        ctx.input(choice, filters[key], function(value) filters[key] = value; display_log(session, ctx, filters) end)
      end)
    end, 'Filter commit log')
    view.map(pane, 'n', 'm', function()
      local row = view.row(pane)
      if not row or not row.oid then return end
      ctx.select({ 'Copy hash', 'Cherry-pick', 'Revert', 'Create branch', 'Create tag', 'Compare with HEAD',
        'Push through commit', 'Interactive rebase from parent', 'Reset branch' }, 'Commit actions', nil, function(action)
        if action == 'Copy hash' then vim.fn.setreg('"', row.oid); return end
        if action == 'Push through commit' then
          ctx.run(session, function()
            local target = require('git_workbench.push').target(session.repo)
            target.through = row.oid
            return target
          end, function(target) ctx.push(session, target) end)
          return
        end
        if action == 'Interactive rebase from parent' then
          ctx.terminal(session, { 'rebase', '-i', row.oid .. '^' })
          return
        end
        if action == 'Compare with HEAD' then
          ctx.run(session, function() return git.run(session.repo, { 'diff', '--no-color', row.oid, 'HEAD', '--' }) end,
            function(text) ctx.content(session, 'revision-diff', text, 'diff') end)
          return
        end
        if action == 'Create branch' or action == 'Create tag' then
          ctx.input(action .. ' at ' .. row.oid:sub(1, 9), nil, function(name)
            local git_action = action == 'Create branch' and 'branch' or 'tag'
            ctx.command(session, { git_action, '--', name, row.oid })
          end)
          return
        end
        if action == 'Reset branch' then
          ctx.select({ '--soft', '--mixed', '--hard' }, 'Reset mode', nil, function(mode)
            ctx.confirm('Reset branch ' .. mode .. ' to ' .. row.oid:sub(1, 9) .. '?', function()
              ctx.command(session, { 'reset', mode, row.oid })
            end)
          end)
          return
        end
        local args = action == 'Cherry-pick' and { 'cherry-pick', row.oid } or { 'revert', '--no-edit', row.oid }
        ctx.confirm(action .. ' ' .. row.oid:sub(1, 9) .. '?', function() ctx.command(session, args) end)
      end)
    end, 'Commit actions')
  end)
end

local function source(session, ctx)
  local row = ctx.current_row(session)
  if row and row.file then return row.file.path end
  local buf = vim.api.nvim_win_is_valid(session.anchor) and vim.api.nvim_win_get_buf(session.anchor) or 0
  local name = vim.api.nvim_buf_get_name(buf)
  local path = name ~= '' and vim.fs.relpath(session.repo.root, name)
  if not path then error('Open a source file in this repository.', 0) end
  return path
end

function M.register(actions, ctx)
  actions.log = function(session) display_log(session, ctx, {}) end
  actions['file-history'] = function(session) display_log(session, ctx, { path = source(session, ctx) }) end
  actions['compare-revisions'] = function(session)
    ctx.input('Base revision', 'HEAD', function(base)
      ctx.input('Target revision (blank for worktree)', '', function(target)
        ctx.input('Path filter (blank for all files)', '', function(path)
          ctx.run(session, function()
            local args = { 'diff', '--no-color', '--no-ext-diff' }
            for _, revision in ipairs({ base, target }) do
              if revision ~= '' then
                args[#args + 1] = git.line(git.run(session.repo, { 'rev-parse', '--verify', '--end-of-options', revision .. '^{tree}' }))
              end
            end
            args[#args + 1] = '--'
            if path ~= '' then args[#args + 1] = path end
            return git.run(session.repo, args)
          end, function(text) ctx.content(session, 'revision-diff', text, 'diff') end)
        end)
      end)
    end)
  end
  actions.blame = function(session)
    local path = source(session, ctx)
    ctx.run(session, function()
      local output = git.run(session.repo, { 'blame', '--line-porcelain', '--', path })
      local rows, oid, owner = {}, nil, nil
      for _, line in ipairs(vim.split(output, '\n', { plain = true })) do
        local hash = line:match('^(%x+) %d+ %d+')
        if hash then oid = hash end
        if vim.startswith(line, 'author ') then owner = line:sub(8) end
        if vim.startswith(line, '\t') then
          rows[#rows + 1] = { oid = oid, text = (oid or ''):sub(1, 9) .. ' ' .. view.display((owner or '') .. '  ' .. line:sub(2)) }
        end
      end
      return rows
    end, function(rows)
      local pane = view.open(session, 'blame', 'right', session.anchor)
      view.rows(pane, rows)
      view.map(pane, 'n', '<CR>', function()
        local row = view.row(pane)
        if row and row.oid and row.oid:find('[1-9a-f]') then
          ctx.run(session, function() return git.run(session.repo, { 'show', '--no-color', row.oid, '--', path }) end,
            function(text) ctx.content(session, 'blame-diff', text, 'diff') end)
        end
      end, 'Review commit for line')
    end)
  end
  actions['ignore-file'] = function(session)
    local path = source(session, ctx)
    if path:find('[\r\n]') then error('Git ignore files cannot express a path containing a newline.', 0) end
    ctx.select({ '.gitignore', 'Local Git exclude' }, 'Add ignore rule to', nil, function(choice)
      ctx.run(session, function()
        local file = fs.join(session.repo.root, '.gitignore')
        if choice == 'Local Git exclude' then
          file = git.line(git.run(session.repo, { 'rev-parse', '--path-format=absolute', '--git-path', 'info/exclude' }))
          vim.fn.mkdir(vim.fs.dirname(file), 'p')
        end
        local previous = fs.read(file) or ''
        local rule = '/' .. path:gsub('([\\%[%]*? ])', '\\%1')
        if not vim.tbl_contains(vim.split(previous, '\n', { plain = true }), rule) then
          assert(fs.atomic(file, previous .. (previous ~= '' and previous:sub(-1) ~= '\n' and '\n' or '') .. rule .. '\n'))
        end
      end, function() ctx.refresh(session) end)
    end)
  end
end

return M
