local commit = require('git_workbench.commit')
local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local push = require('git_workbench.push')
local snapshot = require('git_workbench.snapshot')
local state = require('git_workbench.state')
local view = require('git_workbench.view')
local M = {}

local function paths_for(snap, staging)
  local paths = {}
  for _, file in ipairs(snap.files) do
    local chosen
    if staging then chosen = file.status:match('^[MADRCUT]')
    else chosen = vim.iter(file.atoms or {}):any(function(atom) return atom.checked end) end
    if chosen then paths[#paths + 1] = file.path end
  end
  return paths
end

local function collect(session, ctx, pushing)
  local items, seen = {}, {}
  for _, path in ipairs(vim.fn.sort(vim.tbl_keys(ctx.repositories(session)))) do
    local ok, item = pcall(function()
      local repo = git.discover(path)
      if seen[repo.gitdir] then return end
      seen[repo.gitdir] = true
      local data = state.open(repo, ctx.config().state_dir)
      if pushing then
        local target = push.target(repo)
        if not target.remote or not target.branch or not git.head(repo).oid then return end
        local preview = push.preview(repo, target)
        if #preview.commits == 0 then return end
        return { repo = repo, preview = preview, checked = preview.fast_forward }
      end
      commit.recover(repo)
      local snap = snapshot.read(repo)
      local staging = data.mode == 'staging'
      state.attach(snap, data)
      local paths = paths_for(snap, staging)
      if #paths == 0 then return end
      return { repo = repo, data = data, snap = snap, paths = paths, staging = staging, checked = true }
    end)
    if ok then
      if item then items[#items + 1] = item end
    else
      items[#items + 1] = { repo = { root = path }, failure = tostring(item) }
    end
  end
  return items
end

local function report_after(session, ctx, title, mode, items, message)
  local selected = vim.tbl_filter(function(item) return item.checked and not item.failure end, items)
  if #selected == 0 then error('Select at least one repository.', 0) end
  ctx.confirm(title .. ' in ' .. #selected .. ' repositories?', function()
    ctx.run(session, function()
      local lines = {}
      for _, item in ipairs(selected) do
        local warnings = {}
        local ok, result = pcall(function()
          if mode == 'push' then push.send(item.repo, item.preview); return 'Pushed ' .. item.preview.oid:sub(1, 10) end
          local options = { message = message, reviewed = item.snap }
          for _, path in ipairs(item.paths) do
            local buf = vim.fn.bufnr(fs.join(item.repo.root, path))
            if not item.staging and buf ~= -1 and vim.bo[buf].modified then error('Save ' .. path .. ' before committing.', 0) end
          end
          ctx.checks({ repo = item.repo }, 'before', options, item.paths)
          local created = item.staging and commit.staged(item.repo, options) or commit.changes(item.repo, item.snap, options)
          vim.list_extend(warnings, created.warnings)
          vim.list_extend(warnings, ctx.checks({ repo = item.repo }, 'after', options, item.paths, created.oid))
          local saved, err = pcall(function()
            local data = state.load(item.repo)
            if not item.staging and data.revision == item.data.revision then
              state.collect(item.snap, data, function(atom) return atom.checked end)
            end
            state.record_message(data, created.message, item.staging and 'staging' or item.data.active)
            state.save(item.repo, data)
          end)
          if not saved then warnings[#warnings + 1] = tostring(err) end
          return 'Committed ' .. created.oid:sub(1, 10)
        end)
        lines[#lines + 1] = item.repo.root .. '  ·  ' .. (ok and result or 'Failed: ' .. tostring(result))
        vim.list_extend(lines, warnings)
      end
      return table.concat(lines, '\n')
    end, function(summary)
      ctx.content(session, 'repository-results', summary)
      ctx.refresh_all()
    end)
  end)
end

local function project_view(session, ctx, mode)
  ctx.run(session, function() return collect(session, ctx, mode == 'push') end, function(items)
    local pane = view.open(session, 'repository-' .. mode, 'right', session.anchor)
    local title = mode == 'push' and 'Push selected repositories' or 'Commit selected repositories'
    local function draw()
      local rows = { { text = title .. '  ·  Space Select  Enter Details  ' .. (mode == 'push' and 'p Push' or 'c Message'), hl = 'Title' } }
      for _, item in ipairs(items) do
        rows[#rows + 1] = { key = item.repo.root, item = item, hl = item.failure and 'DiagnosticError' or nil,
          text = (item.failure and ' !  ' or item.checked and '[x] ' or '[ ] ') .. view.display(item.repo.root) }
      end
      if #items == 0 then rows[#rows + 1] = { text = 'No eligible repositories', hl = 'Comment' } end
      view.rows(pane, rows)
    end
    draw()
    view.map(pane, 'n', '<Space>', function()
      local row = view.row(pane)
      if row and row.item and not row.item.failure then row.item.checked = not row.item.checked; draw() end
    end, 'Select repository')
    view.map(pane, 'n', '<CR>', function()
      local row = view.row(pane)
      if not row or not row.item then return end
      local item, lines = row.item, {}
      if item.failure then
        lines[1] = item.failure
      elseif item.preview then
        lines[1] = item.preview.target.remote .. '/' .. item.preview.target.branch
        for _, entry in ipairs(item.preview.commits) do lines[#lines + 1] = entry.oid:sub(1, 10) .. ' ' .. entry.subject end
      else
        lines = vim.tbl_map(view.display, item.paths)
      end
      ctx.content(session, 'repository-preview', table.concat(lines, '\n'))
    end, 'Review repository changes')
    if mode == 'push' then
      view.map(pane, 'n', 'p', function() report_after(session, ctx, 'Push', mode, items) end, title)
      return
    end
    view.map(pane, 'n', 'c', function()
      local editor = view.open(session, 'repository-message', 'below', session.anchor)
      vim.bo[editor.buf].modifiable = true
      vim.bo[editor.buf].filetype = 'gitcommit'
      vim.wo[editor.win].winbar = 'Commit all selected repositories  ·  Ctrl-S submit'
      view.map(editor, { 'n', 'i' }, '<C-s>', function()
        local message = table.concat(vim.api.nvim_buf_get_lines(editor.buf, 0, -1, false), '\n')
        if vim.trim(message) == '' then error('Enter a commit message.', 0) end
        report_after(session, ctx, 'Commit', mode, items, message)
      end, title)
    end, 'Edit shared commit message')
  end)
end

function M.register(actions, ctx)
  actions['commit-repositories'] = function(session) project_view(session, ctx, 'commit') end
  actions['push-repositories'] = function(session) project_view(session, ctx, 'push') end
end

return M
