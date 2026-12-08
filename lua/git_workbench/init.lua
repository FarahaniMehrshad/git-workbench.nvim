local commit = require('git_workbench.commit')
local diff = require('git_workbench.diff')
local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local panel = require('git_workbench.panel')
local push = require('git_workbench.push')
local review = require('git_workbench.review')
local snapshot = require('git_workbench.snapshot')
local state = require('git_workbench.state')
local view = require('git_workbench.view')
local M = {}
local defaults = { width = 38, side = 'left', debounce_ms = 250, protected_branches = { '^main$', '^master$' } }
local config = vim.deepcopy(defaults)
local sessions, roots, actions = {}, {}, {}
local gutter_namespace = vim.api.nvim_create_namespace('git-workbench-gutter')

local function notice(message, level)
  if message and message ~= '' then vim.notify(message, level, { title = 'Git Workbench' }) end
end

local function report(err) notice(tostring(err), vim.log.levels.ERROR) end

local function safe(callback)
  return function(...)
    local ok, err = pcall(callback, ...)
    if not ok then report(err) end
  end
end

local function input(prompt, default, callback)
  vim.ui.input({ prompt = prompt .. ' ', default = default }, safe(function(value)
    if value ~= nil then callback(value) end
  end))
end

local function select(items, prompt, format, callback)
  vim.ui.select(items, { prompt = prompt, format_item = format }, safe(function(item)
    if item ~= nil then callback(item) end
  end))
end

local function confirm(label, callback)
  select({ 'Cancel', 'Confirm' }, label, nil, function(answer)
    if answer == 'Confirm' then callback() end
  end)
end

local refresh
local function run(session, work, done, refreshing, wait_for_refresh)
  if session.busy then
    if wait_for_refresh and session.refreshing and not session.after_refresh then
      session.after_refresh = function() run(session, work, done) end
    else
      notice('A Git operation is already running.', vim.log.levels.WARN)
    end
    return
  end
  session.busy, session.refreshing = true, refreshing
  git.task(work, function(ok, result)
    session.busy, session.refreshing = false, nil
    if ok then
      if done then safe(done)(result) end
    else
      report(result)
    end
    if session.after_refresh and not session.busy then
      local resume = session.after_refresh
      session.after_refresh = nil
      resume()
    end
    if session.pending and not session.busy then
      refresh(session)
    end
  end)
end

local function redraw(session, render_sources)
  panel.render(session)
  local details = session.views.diff
  if details and details.win and vim.api.nvim_win_is_valid(details.win) and details.file and not details.external then
    view.rows(details, panel.diff_rows(details.file, details.list))
  end
  if not render_sources then return end
  if config.gutter ~= false and session.snap then
    local files = {}
    for _, file in ipairs(session.snap.files) do files[file.path] = file end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
        local path = vim.fs.relpath(session.repo.root, vim.api.nvim_buf_get_name(buf))
        if path then
          vim.api.nvim_buf_clear_namespace(buf, gutter_namespace, 0, -1)
          local file = files[path]
          local count = vim.api.nvim_buf_line_count(buf)
          for _, hunk in ipairs(file and file.hunks or {}) do
            local sign = hunk[2] == 0 and '+' or hunk[4] == 0 and '−' or '~'
            vim.api.nvim_buf_set_extmark(buf, gutter_namespace, math.max(0, math.min(count - 1, hunk[3] - 1)), 0, {
              sign_text = sign, sign_hl_group = hunk[2] == 0 and 'DiffAdd' or hunk[4] == 0 and 'DiffDelete' or 'DiffChange', priority = 5,
            })
          end
        end
      end
    end
  end
  if session.snap then review.render_source(session) end
end

local function save(session, changed)
  state.collect(session.snap, session.data)
  state.save(session.repo, session.data, changed)
end

refresh = function(session, done)
  if session.busy then session.pending = true return end
  session.pending = false
  run(session, function()
    commit.recover(session.repo)
    return snapshot.read(session.repo, {
      ignored = session.ignored, max_diff_bytes = config.max_diff_bytes, previous = session.snap,
    })
  end, function(snap)
    session.snap, session.data = snap, state.load(session.repo)
    state.attach(snap, session.data)
    local details = session.views.diff
    if details and details.file then
      local old = details.file.path
      details.file = nil
      for _, file in ipairs(snap.files) do
        if file.path == old or file.old_path == old then details.file = file break end
      end
      if not details.file and not details.external and vim.api.nvim_buf_is_valid(details.buf) then
        view.text(details, 'No remaining changes in ' .. view.display(old))
      end
    end
    redraw(session, true)
    local saved_files = session.data.files
    state.collect(snap, session.data)
    if not vim.deep_equal(saved_files, session.data.files) then state.save(session.repo, session.data, true) end
    if done then done() end
  end, true)
end

local function mutate(session, change, changed)
  if session.busy and (not session.refreshing or not session.snap) then
    error('Wait for Git to finish or refresh the panel before changing the selection.', 0)
  end
  local ok, err = pcall(function() change(); save(session, changed) end)
  if not ok then refresh(session); error(err, 0) end
  redraw(session)
end

local function atoms(rows)
  local result, seen = {}, {}
  for _, row in ipairs(rows) do
    for _, atom in ipairs(row.atoms or {}) do
      if not seen[atom] then
        result[#result + 1], seen[atom] = atom, true
      end
    end
  end
  return result
end

local function toggle(session, rows)
  local selected = atoms(rows)
  if #selected == 0 then return end
  local all = vim.iter(selected):all(function(atom) return atom.checked end)
  mutate(session, function() for _, atom in ipairs(selected) do atom.checked = not all end end, true)
end

local function list_picker(session, prompt, callback)
  select(session.data.lists, prompt, function(list) return list.name end, callback)
end

local function create_list(session, selected)
  local reviewed = session.snap
  input('Changelist name', nil, function(name)
    input('Description (optional)', '', function(description)
      if selected and reviewed ~= session.snap then error('Changes were refreshed. Select the changes again.', 0) end
      mutate(session, function()
        local list = state.create(session.data, name, description)
        for _, atom in ipairs(selected or {}) do atom.list = list.id end
      end)
    end)
  end)
end

local function move(session, selected)
  if #selected == 0 then return end
  local reviewed = session.snap
  local targets = vim.deepcopy(session.data.lists)
  local labels = vim.tbl_map(function(list) return view.display(list.name) end, targets)
  labels[#labels + 1] = 'Create a changelist'
  view.pick(labels, ' Move changes to changelist ', function(index)
    if reviewed ~= session.snap then error('Changes were refreshed. Select the changes again.', 0) end
    local target = targets[index]
    if not target then create_list(session, selected) return end
    mutate(session, function() for _, atom in ipairs(selected) do atom.list = target.id end end)
  end, { numbered = true })
end

local function edit_source(session, row, file)
  file = file or (row and row.file)
  if not file then return end
  local path = fs.join(session.repo.root, file.path)
  if not vim.uv.fs_lstat(path) then notice('That path has been deleted.', vim.log.levels.WARN) return end

  local tab = vim.api.nvim_get_current_tabpage()
  local buf = vim.fn.bufadd(path)
  local function is_editor(win)
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_tabpage(win) ~= tab then return false end
    local config = vim.api.nvim_win_get_config(win)
    return config.relative == '' and not config.external and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ''
      and not vim.wo[win].previewwindow and not vim.wo[win].winfixbuf
  end
  local win = is_editor(session.anchor) and session.anchor or nil
  for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_editor(candidate) then
      if vim.api.nvim_win_get_buf(candidate) == buf then win = candidate break end
      win = win or candidate
    end
  end
  vim.bo[buf].buflisted = true
  if win then
    vim.api.nvim_set_current_win(win)
    if vim.api.nvim_win_get_buf(win) ~= buf then
      vim.api.nvim_cmd({ cmd = 'buffer', args = { tostring(buf) }, mods = { hide = true } }, {})
    end
  else
    win = vim.api.nvim_open_win(buf, true, { split = 'left', win = 0 })
  end

  local line = row and row.line
  if line then
    local count = vim.api.nvim_buf_line_count(buf)
    if file.new_text then
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      if vim.bo[buf].endofline then text = text .. '\n' end
      line = diff.line_in_text(file.new_text, text, line)
    end
    vim.api.nvim_win_set_cursor(win, { math.max(1, math.min(line, count)), 0 })
    vim.cmd.normal({ args = { 'zv' }, bang = true })
  end
end

local function bind_diff_source(session, pane)
  for _, key in ipairs({ 'o', '<CR>' }) do
    view.map(pane, 'n', key, function()
      if pane.file then edit_source(session, view.row(pane), pane.file) end
    end, 'Open source at the selected line')
  end
end

local function content(session, name, text, filetype)
  local details = view.open(session, name, 'right', session.anchor)
  details.external = true
  view.text(details, text, filetype)
  return details
end

local function compare(session, file)
  run(session, function()
    local result = {}
    if file.base and file.base.mode ~= '160000' then result[1] = git.run(session.repo, { 'cat-file', 'blob', file.base.oid }) end
    if file.staged and file.staged.mode ~= '160000' then result[2] = git.run(session.repo, { 'cat-file', 'blob', file.staged.oid }) end
    result[3] = file.new_text or fs.read(fs.join(session.repo.root, file.path))
    return result
  end, function(text)
    vim.cmd.tabnew()
    local anchor = vim.api.nvim_get_current_win()
    local previous
    for index, name in ipairs({ 'HEAD', 'Index', 'Worktree' }) do
      local comparison = view.open(session, 'compare-' .. name .. '-' .. vim.api.nvim_get_current_tabpage(), 'right', previous or anchor)
      view.text(comparison, text[index] or '')
      vim.wo[comparison.win].winbar = name .. '  ·  ' .. view.display(file.path):gsub('%%', '%%%%')
      vim.cmd.diffthis()
      previous = comparison.win
    end
    vim.api.nvim_win_close(anchor, false)
  end)
end

local function staging_diff(session, row)
  local original = row.file
  local unstage = row.group == 'staged'
  run(session, function()
    local base = unstage and original.base or not unstage and original.staged or nil
    local work = unstage and original.staged or not unstage and original.work or nil
    local function text(entry, worktree)
      if not entry then return '' end
      if entry.mode == '160000' then return end
      if worktree then return original.new_text end
      return git.blobs(session.repo, { entry }, nil, config.max_diff_bytes or 2 * 1024 * 1024)[entry.oid]
    end
    local file = { path = original.path, old_path = original.old_path, base = base, work = work,
      old_text = text(base, false), new_text = text(work, not unstage) }
    diff.fragments(file)
    return file
  end, function(file)
    local pane = view.open(session, 'index-diff', 'right', session.anchor)
    pane.file = file
    local rows = panel.diff_rows(file)
    table.insert(rows, 1, { text = unstage and 'u Unstage selection  ·  3 Compare' or 's Stage selection  ·  3 Compare', hl = 'Title' })
    view.rows(pane, rows)
    local reviewed = session.snap
    local function apply(selected_rows)
      local selected_atoms = atoms(selected_rows)
      if #selected_atoms == 0 then return end
      local selected = {}
      for _, atom in ipairs(selected_atoms) do selected[atom] = true end
      run(session, function()
        if file.hunks then
          commit.stage_fragment(session.repo, reviewed, file, selected, unstage)
        else
          if fs.fingerprint(session.repo.index) ~= reviewed.index_id then error('The index changed. Refresh the staging diff.', 0) end
          local paths = { file.path }
          if file.old_path and (unstage or reviewed.base[file.old_path] or reviewed.staged[file.old_path]) then
            paths[#paths + 1] = file.old_path
          end
          commit.stage(session.repo, paths, unstage)
        end
      end, function()
        if vim.api.nvim_win_is_valid(pane.win) then vim.api.nvim_win_close(pane.win, false) end
        refresh(session)
      end)
    end
    view.bind_multiple(pane, unstage and 'u' or 's', apply, unstage and 'Unstage selected lines' or 'Stage selected lines')
    view.map(pane, 'n', '3', function() compare(session, original) end, 'Compare HEAD, index, and worktree')
    bind_diff_source(session, pane)
  end)
end

local function show_diff(session, row)
  if not row then return end
  if row.kind == 'group' then
    session.collapsed[row.group] = not session.collapsed[row.group]
    panel.render(session)
    return
  end
  if not row.file then return end
  if row.file.conflict then actions.resolve(session, row.file) return end
  if session.data.mode == 'staging' and row.group ~= 'ignored' then staging_diff(session, row) return end
  if row.file.problem then compare(session, row.file) return end
  local details = view.open(session, 'diff', 'right', session.anchor)
  details.file, details.list, details.external = row.file, row.group, false
  view.rows(details, panel.diff_rows(details.file, details.list))
  view.bind_multiple(details, '<Space>', function(rows) toggle(session, rows) end, 'Include or exclude changes')
  view.bind_multiple(details, 'm', function(rows) move(session, atoms(rows)) end, 'Move changes at the cursor')
  bind_diff_source(session, details)
  view.map(details, 'n', 'c', function() actions.commit(session) end, 'Git Workbench commit')
  view.map(details, 'n', 'C', function() actions['commit-push'](session) end, 'Git Workbench commit-push')
end

local function stage_rows(session, rows, unstage)
  local paths = {}
  for _, row in ipairs(rows) do
    for _, file in ipairs(row.files or (row.file and { row.file } or {})) do
      paths[file.path] = true
      if file.old_path then paths[file.old_path] = true end
    end
  end
  if next(paths) then
    run(session, function() commit.stage(session.repo, vim.tbl_keys(paths), unstage) end, function() refresh(session) end)
  end
end

local function unversioned_file_stat(path)
  local parent = vim.fs.dirname(path)
  local real_parent = vim.uv.fs_realpath(parent)
  if not real_parent or vim.fs.normalize(real_parent, { expand_env = false }) ~= parent then return end
  local stat = vim.uv.fs_lstat(path)
  if stat and (stat.type == 'file' or stat.type == 'link') then
    return { type = stat.type, dev = stat.dev, ino = stat.ino, size = stat.size, mtime = stat.mtime, ctime = stat.ctime }
  end
end

local function checked_unversioned(files)
  return vim.tbl_filter(function(file)
    return file.untracked and vim.iter(file.atoms or {}):any(function(atom) return atom.checked end)
  end, files)
end

local function unversioned_rows(rows, include_checked_group)
  local files = {}
  for _, row in ipairs(rows) do
    if row.group == state.unversioned then
      if row.file and row.file.untracked then
        files[#files + 1] = row.file
      elseif row.kind == 'group' and include_checked_group then
        vim.list_extend(files, checked_unversioned(row.files))
      end
    end
  end
  return files
end

local function delete_unversioned(session, files)
  if #files == 0 then
    notice('Select unversioned file rows or check files under Unversioned Files.', vim.log.levels.WARN)
    return
  end

  local targets, names = {}, {}
  for _, file in ipairs(files) do
    local path, name = fs.join(session.repo.root, file.path), view.display(file.path)
    local stat = unversioned_file_stat(path)
    if not stat then error('Cannot delete this unversioned file: ' .. name, 0) end
    targets[#targets + 1] = { path = path, relative = file.path, name = name, stat = stat }
    names[#names + 1] = name
  end

  view.pick({ 'Cancel', 'Confirm deletion' }, ' Delete untracked files ', function(index)
    if index ~= 2 then return end
    run(session, function()
      local status = snapshot.status(session.repo)
      for _, target in ipairs(targets) do
        local current = status[target.relative]
        if not current or not current.untracked or current.xy
          or not vim.deep_equal(target.stat, unversioned_file_stat(target.path)) then
          return { 'File status or contents changed. Review the selection again: ' .. target.name }
        end
        local buf = vim.fn.bufnr(target.path)
        if buf ~= -1 and vim.bo[buf].modified then
          return { 'Save or discard unsaved buffer changes before deleting: ' .. target.name }
        end
      end

      local failures = {}
      for _, target in ipairs(targets) do
        local ok, err = vim.uv.fs_unlink(target.path)
        if not ok then failures[#failures + 1] = 'Could not delete ' .. target.name .. ': ' .. err end
      end
      return failures
    end, function(failures)
      refresh(session)
      if #failures > 0 then report(table.concat(failures, '\n')) end
    end, false, true)
  end, { numbered = true, details = vim.list_extend({ 'Permanently delete these files from disk:' }, names) })
end

local function refresh_later(session)
  session.refresh_generation = (session.refresh_generation or 0) + 1
  local generation = session.refresh_generation
  vim.defer_fn(function()
    if generation == session.refresh_generation then refresh(session) end
  end, config.debounce_ms)
end

local function current_row(session)
  local buf = vim.api.nvim_get_current_buf()
  for _, current in pairs(session.views) do
    if current.buf == buf then return view.row(current) end
  end
end

local function source_win(session)
  local win = vim.api.nvim_get_current_win()
  if not vim.b.git_workbench then session.anchor = win end
end

local function changes_edge_offset(win)
  local column = vim.api.nvim_win_get_position(win)[2]
  if config.side == 'right' then
    return vim.o.columns - column - vim.api.nvim_win_get_width(win)
  end
  return column
end

local function layout_changes(win, opening)
  local moved = (config.side == 'left' or config.side == 'right') and changes_edge_offset(win) > 0
  if moved then
    vim.api.nvim_win_set_config(win, { split = config.side, win = -1 })
  end
  local width = type(config.width) == 'function' and config.width() or config.width
  local current = vim.api.nvim_win_get_width(win)
  if current ~= width and (opening or moved or current > width) then vim.api.nvim_win_set_width(win, width) end
end

local function layout_visible_changes()
  local closest, offset
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    local session = sessions[vim.b[buf].git_workbench]
    local changes = session and session.views.changes
    if changes and changes.buf == buf and changes.win == win and vim.api.nvim_win_get_config(win).relative == '' then
      local distance = changes_edge_offset(win)
      if not offset or distance < offset then closest, offset = win, distance end
    end
  end
  if closest then layout_changes(closest) end
end

local function open_panel(session)
  source_win(session)
  local changes = view.open(session, 'changes', config.side, session.anchor)
  vim.wo[changes.win].winfixwidth = true
  layout_changes(changes.win, true)
  view.map(changes, 'n', '<CR>', function() show_diff(session, view.row(changes)) end, 'Open diff or expand group')
  view.map(changes, 'n', 'o', function() edit_source(session, view.row(changes)) end, 'Open source file')
  view.map(changes, 'n', '<C-k>', function()
    local row = view.row(changes)
    if not row or not row.file then return end
    local path = fs.join(session.repo.root, row.file.path)
    vim.lsp.util.open_floating_preview({ view.display(path) }, 'text', {
      border = 'rounded',
      focus = false,
      wrap = true,
      max_width = math.max(1, math.min(100, vim.o.columns - 4)),
      close_events = { 'CursorMoved', 'BufLeave', 'WinLeave', 'InsertEnter' },
    })
  end, 'Show full file path')
  view.bind_multiple(changes, '<Space>', function(rows) toggle(session, rows) end, 'Include or exclude changes')
  view.bind_multiple(changes, 'm', function(rows) move(session, atoms(rows)) end, 'Move changes at the cursor')
  view.bind_multiple(changes, 's', function(rows) stage_rows(session, rows, false) end, 'Stage paths')
  view.bind_multiple(changes, 'u', function(rows) stage_rows(session, rows, true) end, 'Unstage paths')
  view.map(changes, 'x', '<Del>', function()
    delete_unversioned(session, unversioned_rows(view.selected(changes, true)))
  end, 'Delete selected unversioned files')
  for key, name in pairs({ r = 'refresh', n = 'new-list', a = 'active-list', A = 'select-active', e = 'rename-list',
    d = 'delete-list', ['<Del>'] = 'delete-unversioned', c = 'commit', C = 'commit-push', t = 'staging', p = 'push' }) do
    view.map(changes, 'n', key, function() actions[name](session) end, 'Git Workbench ' .. name)
  end
  panel.render(session)
end

local function unsaved_selection(session, predicate)
  local selected = {}
  for _, file in ipairs(session.snap.files) do
    if vim.iter(file.atoms or {}):any(predicate or function(atom) return atom.checked end) then
      selected[fs.join(session.repo.root, file.path)] = true
    end
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].modified and selected[vim.fs.normalize(vim.api.nvim_buf_get_name(buf))] then
      error('Save the selected buffer before committing: ' .. vim.api.nvim_buf_get_name(buf), 0)
    end
  end
end

local function run_checks(session, phase, options, paths, oid)
  local failures = {}
  for _, check in ipairs(config.checks or {}) do
    if (check.phase or 'before') == phase then
      local ok, err = pcall(function()
        local context = { root = session.repo.root, paths = paths, oid = oid, message = options.message }
        local argv = check.command
        if type(argv) == 'function' then argv = argv(context) end
        if argv then
          local result = git.process(argv, { cwd = session.repo.root, timeout = check.timeout or 120000,
            env = { GIT_WORKBENCH_COMMIT = oid or '' }, stdin = table.concat(paths, '\0') .. '\0' })
          if result.code ~= 0 then error(git.error(result), 0) end
        end
      end)
      if not ok then
        local reason = (check.name or 'Commit check') .. ' failed: ' .. tostring(err)
        if phase == 'before' then error(reason, 0) end
        failures[#failures + 1] = reason
      end
    end
  end
  return failures
end

local function open_message(session, with_push, amend, prefill, scope)
  local draft = session.data.mode == 'staging' and 'staging' or session.data.active
  local existing = session.views.message
  local reuse = existing and not scope and not existing.scope and existing.draft == draft and existing.amend == amend and existing.win
    and vim.api.nvim_win_is_valid(existing.win)
  local message = view.open(session, 'message', 'below', session.anchor)
  vim.bo[message.buf].buftype = 'acwrite'
  vim.bo[message.buf].filetype = 'gitcommit'
  vim.bo[message.buf].modifiable = true
  vim.wo[message.win].wrap = true
  vim.api.nvim_win_set_height(message.win, 9)
  vim.wo[message.win].winbar = (amend and 'Amend' or 'Commit') .. (with_push and ' and Push' or '') .. '  ·  Ctrl-S submit  ·  g? options'
  message.draft, message.amend, message.push, message.scope = draft, amend, with_push, scope
  if not reuse then
    message.options = { hooks = true }
    local list = state.find(session.data, draft)
    local text = prefill or session.data.drafts[draft] or list and list.description or ''
    if text == '' and session.template then text = session.template end
    vim.api.nvim_buf_set_lines(message.buf, 0, -1, false, vim.split(text, '\n', { plain = true }))
    vim.bo[message.buf].modified = false
  end
  local function persist()
    local text = table.concat(vim.api.nvim_buf_get_lines(message.buf, 0, -1, false), '\n')
    local data = state.load(session.repo)
    local same_revision = session.data.revision == data.revision
    data.drafts[message.draft] = text ~= '' and text or nil
    state.save(session.repo, data)
    if same_revision then session.data.revision, session.data.drafts = data.revision, data.drafts end
    vim.bo[message.buf].modified = false
    return text
  end
  local autocmds = vim.api.nvim_create_augroup('GitWorkbenchMessage' .. message.buf, { clear = true })
  vim.api.nvim_create_autocmd({ 'BufLeave', 'BufWriteCmd', 'TextChanged', 'TextChangedI' }, {
    group = autocmds, buffer = message.buf, callback = safe(function()
      if vim.bo[message.buf].modified then persist() end
    end),
  })
  local function submit()
    if session.busy then error('Wait for the Git refresh before submitting.', 0) end
    if message.scope and session.snap ~= message.scope.snapshot then
      error('The editor diff was refreshed. Open the hunk commit again.', 0)
    end
    local predicate = message.scope and message.scope.predicate
    if session.data.mode == 'changes' then unsaved_selection(session, predicate) end
    local options = vim.tbl_extend('force', message.options, { message = persist(), amend = message.amend,
      predicate = predicate, reviewed = session.snap })
    local was_staging = session.data.mode == 'staging'
    local paths = {}
    for _, file in ipairs(session.snap.files) do
      if was_staging and file.status:match('^[MADRCUT]') or not was_staging
        and vim.iter(file.atoms or {}):any(predicate or function(atom) return atom.checked end) then
        paths[#paths + 1] = file.path
      end
    end
    run(session, function()
      run_checks(session, 'before', options, paths)
      local result = was_staging and commit.staged(session.repo, options) or commit.changes(session.repo, session.snap, options)
      vim.list_extend(result.warnings, run_checks(session, 'after', options, paths, result.oid))
      return result
    end, function(result)
      local data = state.load(session.repo)
      if not was_staging and data.revision == session.data.revision then
        state.collect(session.snap, data, predicate or function(atom) return atom.checked end)
      end
      state.record_message(data, result.message, message.draft)
      state.save(session.repo, data)
      vim.bo[message.buf].modified = false
      if vim.api.nvim_win_is_valid(message.win) then vim.api.nvim_win_close(message.win, false) end
      notice('Committed ' .. result.oid:sub(1, 12))
      for _, warning in ipairs(result.warnings) do notice(warning, vim.log.levels.WARN) end
      if message.push then actions.push(session) end
      refresh(session)
    end)
  end
  view.map(message, { 'n', 'i' }, '<C-s>', submit, 'Create commit')
  view.map(message, 'n', 'g?', function()
    select({ 'Submit', 'Recent messages', 'Author', 'Toggle sign-off', 'Toggle signing', 'Toggle verification hooks' },
      'Commit actions', nil, function(action)
        if action == 'Submit' then
          submit()
        elseif action == 'Recent messages' then
          select(session.data.history, 'Commit message', function(item) return item:match('[^\r\n]+') or item end, function(item)
            vim.api.nvim_buf_set_lines(message.buf, 0, -1, false, vim.split(item, '\n', { plain = true }))
          end)
        elseif action == 'Author' then
          input('Name <email>', message.options.author, function(author) message.options.author = author end)
        else
          local key = ({ ['Toggle sign-off'] = 'signoff', ['Toggle signing'] = 'sign', ['Toggle verification hooks'] = 'hooks' })[action]
          message.options[key] = not message.options[key]
          notice(action:sub(8) .. (message.options[key] and ' enabled' or ' disabled'))
        end
      end)
  end, 'Commit options')
end

local function commit_message(session, with_push, amend, scope)
  run(session, function()
    local name = git.line(git.run(session.repo, { 'config', '--path', '--get', 'commit.template' }, { allow_failure = true }))
    local absolute = name:match('^[/\\]') or name:match('^%a:[/\\]')
    session.template = name ~= '' and fs.read(absolute and name or fs.join(session.repo.root, name)) or nil
    if amend then return git.run(session.repo, { 'show', '-s', '--format=%B', 'HEAD' }) end
  end, function(prefill) open_message(session, with_push, amend, prefill, scope) end)
end

local push_view
local function edit_target(session, target)
  run(session, function() return push.remotes(session.repo) end, function(remotes)
    local choices = vim.list_extend(remotes, { 'Add remote…' })
    select(choices, 'Push remote', nil, function(remote)
      local function choose_branch(remote_name)
        input('Destination branch', target.branch, function(branch)
          target.remote, target.branch = remote_name, branch
          push_view(session, target)
        end)
      end
      if remote == 'Add remote…' then
        input('Remote name', 'origin', function(name)
          input('Remote URL', nil, function(url)
            run(session, function() git.run(session.repo, { 'remote', 'add', '--', name, url }) end, function() choose_branch(name) end)
          end)
        end)
      else
        choose_branch(remote)
      end
    end)
  end)
end

push_view = function(session, target)
  if target and (not target.remote or not target.branch) then edit_target(session, target) return end
  run(session, function()
    target = target or push.target(session.repo)
    if not target.remote or not target.branch then return end
    local ok, preview = pcall(push.preview, session.repo, target)
    if ok then return preview end
    if not target.through and target.source:match('^refs/heads/')
      and tostring(preview):find('terminal prompts disabled', 1, true) then
      return { terminal_required = true }
    end
    error(preview, 0)
  end, function(preview)
    if not preview then edit_target(session, target) return end
    if preview.terminal_required then actions['push-terminal'](session, target); return end
    local pane = view.open(session, 'push', 'right', session.anchor)
    local rows = {
      { text = ('Push to %s/%s'):format(target.remote, target.branch), hl = 'Title' },
      { text = 'p Push  F Force with lease  t Target  c Push through  T Tags  u Set upstream', hl = 'Comment' },
      { text = ('Tags %s  ·  Upstream %s'):format(target.tags, target.track and 'on' or 'off') },
    }
    if not preview.fast_forward then rows[#rows + 1] = { text = 'Destination has newer history  ·  U Update from destination', hl = 'DiagnosticWarn' } end
    if #preview.commits == 0 then rows[#rows + 1] = { text = 'No outgoing commits', hl = 'Comment' } end
    for _, item in ipairs(preview.commits) do
      rows[#rows + 1] = { key = item.oid, commit = item, text = item.oid:sub(1, 10) .. ' ' .. view.display(item.subject) }
    end
    view.rows(pane, rows)
    local function send(force)
      confirm(('Push %s to %s/%s%s?'):format(preview.oid:sub(1, 10), target.remote, target.branch,
        force and ' with force-with-lease' or ''), function()
        run(session, function()
          local output, warning = push.send(session.repo, preview, { force = force, protected = config.protected_branches })
          return { output = output, warning = warning }
        end, function(result)
          notice(result.warning or 'Push complete', result.warning and vim.log.levels.WARN or nil)
          refresh(session)
          if vim.api.nvim_win_is_valid(pane.win) then vim.api.nvim_win_close(pane.win, false) end
        end)
      end)
    end
    view.map(pane, 'n', 'p', function() send(false) end, 'Push reviewed commits')
    view.map(pane, 'n', 'F', function() send(true) end, 'Force push with lease')
    view.map(pane, 'n', 't', function() edit_target(session, target) end, 'Change push destination')
    view.map(pane, 'n', 'U', function()
      select({ 'Merge', 'Rebase' }, 'Update from push destination', nil, function(method)
        confirm(('%s from %s/%s?'):format(method, target.remote, target.branch), function()
          run(session, function()
            if git.head(session.repo).ref ~= target.source or target.through then
              error('Check out the source branch and preview its full history before updating.', 0)
            end
            local _, result = git.run(session.repo, { 'pull', method == 'Merge' and '--no-rebase' or '--rebase',
              '--', target.remote, target.branch }, { allow_failure = true })
            return result
          end, function(result)
            if result.code ~= 0 then report(git.error(result)); refresh(session); return end
            refresh(session, function() push_view(session, target) end)
          end)
        end)
      end)
    end, 'Update branch from push destination')
    view.map(pane, 'n', 'u', function() target.track = not target.track; push_view(session, target) end, 'Toggle upstream tracking')
    view.map(pane, 'n', 'T', function()
      select({ 'none', 'follow', 'all' }, 'Push tags', nil, function(tags) target.tags = tags; push_view(session, target) end)
    end, 'Choose tags to push')
    view.map(pane, 'n', 'c', function()
      local row = view.row(pane)
      if row and row.commit then target.through = row.commit.oid; push_view(session, target) end
    end, 'Push through this commit')
    view.map(pane, 'n', 'a', function() target.through = nil; push_view(session, target) end, 'Preview all outgoing commits')
    view.map(pane, 'n', '<CR>', function()
      local row = view.row(pane)
      if row and row.commit then
        run(session, function() return git.run(session.repo, { 'show', '--no-color', '--format=fuller', row.commit.oid }) end,
          function(text) content(session, 'outgoing-diff', text, 'diff') end)
      end
    end, 'Review outgoing commit diff')
  end)
end

actions.refresh = refresh
actions.changes = function(session) open_panel(session); refresh(session) end
actions['new-list'] = function(session) create_list(session) end
actions['move-checked'] = function(session)
  local selected = {}
  for _, file in ipairs(session.snap and session.snap.files or {}) do
    for _, atom in ipairs(file.atoms or {}) do
      if atom.checked then selected[#selected + 1] = atom end
    end
  end
  if #selected == 0 then error('Check the changes you want to move with Space.', 0) end
  move(session, selected)
end
local function session_context(session)
  local active = vim.api.nvim_win_is_valid(session.anchor) and vim.api.nvim_win_get_buf(session.anchor) or 0
  local buffers = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local name = vim.api.nvim_buf_get_name(buf)
      local rel = name ~= '' and vim.fs.relpath(session.repo.root, name)
      if rel then buffers[#buffers + 1] = rel end
    end
  end
  return { buffers = buffers, file = vim.fs.relpath(session.repo.root, vim.api.nvim_buf_get_name(active)),
    cursor = vim.api.nvim_win_is_valid(session.anchor) and vim.api.nvim_win_get_cursor(session.anchor) or { 1, 0 } }
end

local function restore_context(session, context)
  if not context then return end
  for _, path in ipairs(context.buffers) do
    local name = fs.join(session.repo.root, path)
    if vim.uv.fs_stat(name) then vim.fn.bufload(vim.fn.bufadd(name)) end
  end
  if context.file and vim.api.nvim_win_is_valid(session.anchor) then
    local file = fs.join(session.repo.root, context.file)
    if vim.uv.fs_stat(file) then
      vim.api.nvim_win_call(session.anchor, function()
        vim.api.nvim_cmd({ cmd = 'edit', args = { file } }, {})
        local line = math.min(context.cursor[1], vim.api.nvim_buf_line_count(0))
        vim.api.nvim_win_set_cursor(0, { line, context.cursor[2] })
      end)
    end
  end
end

actions['track-context'] = function(session)
  list_picker(session, 'Toggle editor context for changelist', function(item)
    mutate(session, function()
      local list = state.find(session.data, item.id)
      if not list then error('The changelist has been removed.', 0) end
      list.track_context = not list.track_context
      if list.track_context then list.context = session_context(session) else list.context = nil end
    end)
  end)
end
actions['active-list'] = function(session)
  local row = current_row(session)
  local list = row and state.find(session.data, row.group)
  local function activate(item)
    refresh(session, function()
      local next_list = state.find(session.data, item.id)
      if not next_list then error('The changelist has been removed.', 0) end
      if session.data.active == item.id then return end
      mutate(session, function()
        local previous = state.find(session.data, session.data.active)
        if previous.track_context then previous.context = session_context(session) end
        session.data.active = item.id
      end)
      if next_list.track_context then restore_context(session, next_list.context) end
    end)
  end
  if list then activate(list) else list_picker(session, 'Set active changelist', activate) end
end
actions['select-active'] = function(session)
  mutate(session, function()
    for _, file in ipairs(session.snap.files) do
      for _, atom in ipairs(file.atoms or {}) do if atom.list == session.data.active then atom.checked = true end end
    end
  end)
end
actions['rename-list'] = function(session)
  local function edit(list)
    input('Changelist name', list.name, function(name)
      input('Description (optional)', list.description, function(description)
        mutate(session, function() state.rename(session.data, state.find(session.data, list.id), name, description) end)
      end)
    end)
  end
  local row = current_row(session)
  local list = row and state.find(session.data, row.group)
  if list then edit(list) else list_picker(session, 'Edit changelist', edit) end
end
actions['delete-list'] = function(session)
  local function remove(list)
    confirm('Delete changelist ' .. list.name .. ' and move its changes to the active list?', function()
      mutate(session, function() state.delete(session.snap, session.data, list.id) end)
    end)
  end
  local row = current_row(session)
  local list = row and state.find(session.data, row.group)
  if list then remove(list) else list_picker(session, 'Delete changelist', remove) end
end
actions['delete-unversioned'] = function(session)
  local changes = session.views.changes
  if not changes or changes.buf ~= vim.api.nvim_get_current_buf() then
    notice('Select files in the Unversioned Files section of the Changes panel.', vim.log.levels.WARN)
    return
  end
  delete_unversioned(session, unversioned_rows(view.selected(changes, false), true))
end
actions['delete-checked-unversioned'] = function(session)
  delete_unversioned(session, checked_unversioned(session.snap and session.snap.files or {}))
end
actions.staging = function(session)
  mutate(session, function() session.data.mode = session.data.mode == 'changes' and 'staging' or 'changes' end)
end
actions.ignored = function(session) session.ignored = not session.ignored; refresh(session) end
actions.commit = function(session) commit_message(session, false, false) end
actions.amend = function(session) commit_message(session, false, true) end
actions['commit-push'] = function(session) commit_message(session, true, false) end
actions.push = function(session) push_view(session) end
local function repository_paths(session)
  local paths = { [session.repo.root] = true }
  for _, known in pairs(sessions) do paths[known.repo.root] = true end
  for _, path in ipairs(config.repositories or {}) do paths[vim.fs.abspath(path)] = true end
  return paths
end

actions.repositories = function(session)
  local paths = repository_paths(session)
  local choices = vim.fn.sort(vim.tbl_keys(paths))
  vim.list_extend(choices, { 'Open another repository…', 'Fetch all repositories' })
  local function open_root(path)
    vim.cmd.tabnew()
    vim.api.nvim_cmd({ cmd = 'tcd', args = { path } }, {})
    M.open()
  end
  select(choices, 'Git repositories', nil, function(choice)
    if choice == 'Open another repository…' then
      input('Repository directory', session.repo.root, open_root)
    elseif choice == 'Fetch all repositories' then
      run(session, function()
        local results = {}
        for path in pairs(paths) do
          local _, result = git.run({ root = path }, { 'fetch', '--all' }, { allow_failure = true })
          results[#results + 1] = path .. (result.code == 0 and '  Fetched' or '  ' .. git.error(result))
        end
        table.sort(results)
        return table.concat(results, '\n')
      end, function(summary)
        content(session, 'repository-fetch', summary)
        for _, known in pairs(sessions) do refresh_later(known) end
      end)
    else
      open_root(choice)
    end
  end)
end
actions.hunk = function(session)
  local buf = vim.api.nvim_win_get_buf(session.anchor)
  local path = vim.fs.relpath(session.repo.root, vim.api.nvim_buf_get_name(buf))
  local line = vim.api.nvim_win_get_cursor(session.anchor)[1]
  for _, file in ipairs(session.snap.files) do
    if file.path == path then
      for _, hunk in ipairs(file.hunks or {}) do
        if line >= math.max(1, hunk[3]) and line <= math.max(1, hunk[3] + math.max(1, hunk[4]) - 1) then
          local row = { file = file, atoms = hunk.atoms }
          select({ 'Show diff', 'Move to changelist', 'Toggle inclusion', 'Commit this hunk', 'Amend with this hunk' },
            'Editor hunk', nil, function(choice)
              if choice == 'Show diff' then show_diff(session, row)
              elseif choice == 'Move to changelist' then move(session, { row })
              elseif choice == 'Toggle inclusion' then toggle(session, { row })
              else
                if session.data.mode == 'staging' then error('Switch to changelists to commit an editor hunk.', 0) end
                local scope = { snapshot = session.snap, predicate = function(atom) return atom.hunk == hunk end }
                commit_message(session, false, choice == 'Amend with this hunk', scope)
              end
            end)
          return
        end
      end
    end
  end
  notice('There is no saved change at the cursor.')
end
local action_labels = {
  ['rollback-checked'] = 'Rollback checked tracked files',
  rollback = 'Rollback file under cursor',
  ['delete-checked-unversioned'] = 'Delete checked untracked files',
  ['new-list'] = 'Create changelist',
  ['move-checked'] = 'Move checked changes to a changelist',
  ['active-list'] = 'Set active changelist',
  ['select-active'] = 'Check all changes in the active changelist',
  ['rename-list'] = 'Edit changelist',
  ['delete-list'] = 'Delete changelist',
  ['track-context'] = 'Toggle editor context for a changelist',
  ['delete-unversioned'] = 'Delete untracked files at the current row',
  changes = 'Open Changes panel',
  commit = 'Commit checked changes',
  ['commit-push'] = 'Commit and open push preview',
  hunk = 'Actions for the saved hunk at the cursor',
  ignored = 'Toggle ignored files',
  init = 'Initialize a Git repository',
  log = 'View commit log',
  push = 'Preview outgoing commits',
  staging = 'Toggle staging mode',
}

actions.actions = function(session)
  local names = { 'rollback-checked', 'rollback', 'delete-checked-unversioned', 'new-list', 'move-checked' }
  for _, name in ipairs(vim.fn.sort(vim.tbl_keys(actions))) do
    if name ~= 'actions' and not vim.tbl_contains(names, name) then names[#names + 1] = name end
  end

  local labels, callbacks = {}, {}
  for _, name in ipairs(names) do
    labels[#labels + 1] = action_labels[name] or name:gsub('-', ' '):gsub('^%l', string.upper)
    callbacks[#callbacks + 1] = function() actions[name](session) end
  end

  if vim.b.git_workbench == session.id then
    local bindings = vim.api.nvim_buf_get_keymap(0, 'n')
    table.sort(bindings, function(a, b) return a.lhs < b.lhs end)
    for _, binding in ipairs(bindings) do
      local command = binding.desc and binding.desc:match('^Git Workbench (.+)$')
      if binding.desc and binding.callback and not actions[command] then
        labels[#labels + 1] = ('%s [%s]'):format(binding.desc, binding.lhs)
        callbacks[#callbacks + 1] = binding.callback
      end
    end
  end

  view.pick(labels, ' Git Workbench actions ', safe(function(index) callbacks[index]() end))
end

local function start_dir()
  local name = vim.api.nvim_buf_get_name(0)
  if vim.bo.buftype == '' and name ~= '' then
    local dirname = vim.fs.dirname(name)
    if dirname and fs.exists(dirname) then return dirname end
  end
  return vim.fn.getcwd()
end

function M.open(action)
  action = (action == nil or action == '') and 'changes' or action
  local handler = actions[action]
  if not handler then error('Unknown Git Workbench action ' .. action, 0) end
  if action == 'init' or action == 'clone' then handler({ anchor = vim.api.nvim_get_current_win(), repo = { root = start_dir() } }); return end
  local function open_session(session)
    if session.snap or action == 'changes' or action == 'recent-branches' then
      handler(session)
    else
      refresh(session, function() handler(session) end)
    end
  end
  local session = sessions[vim.b.git_workbench]
  if session then open_session(session) return end
  local path, anchor = start_dir(), vim.api.nvim_get_current_win()
  git.task(function() return git.discover(path) end, function(ok, repo)
    if not ok then report(repo) return end
    safe(function()
      session = roots[repo.gitdir]
      if not session then
        local id = fs.digest(repo.gitdir):sub(1, 16)
        session = { id = id, repo = repo, views = {}, collapsed = {}, data = state.open(repo, config.state_dir), anchor = anchor }
        roots[repo.gitdir], sessions[id] = session, session
      end
      if vim.api.nvim_win_is_valid(anchor) then session.anchor = anchor end
      open_session(session)
    end)()
  end)
end

function M.setup(options)
  config = vim.tbl_extend('force', vim.deepcopy(defaults), options or {})
  git.executable = config.git or 'git'
  push.hooks = config.push_hooks
end

function M.install()
  vim.api.nvim_create_user_command('GitWorkbench', safe(function(args) M.open(args.args) end), {
    nargs = '?', complete = function(lead)
      return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, vim.fn.sort(vim.tbl_keys(actions)))
    end,
  })
  local group = vim.api.nvim_create_augroup('GitWorkbench', { clear = true })
  local layout_queued = false
  vim.api.nvim_create_autocmd({ 'WinNew', 'WinResized', 'VimResized', 'TabEnter' }, {
    group = group, callback = function()
      if layout_queued then return end
      layout_queued = true
      -- Other sidebars may move themselves while their window is opening.
      vim.schedule(safe(function()
        layout_queued = false
        layout_visible_changes()
      end))
    end,
  })
  vim.api.nvim_create_autocmd({ 'BufWritePost', 'FocusGained' }, {
    group = group, callback = function(event)
      for _, session in pairs(sessions) do
        if event.event == 'FocusGained' or vim.fs.relpath(session.repo.root, vim.api.nvim_buf_get_name(event.buf)) then
          refresh_later(session)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufModifiedSet', {
    group = group, callback = function(event)
      if vim.bo[event.buf].buftype ~= '' then return end
      local name = vim.api.nvim_buf_get_name(event.buf)
      for _, session in pairs(sessions) do
        local path = name ~= '' and vim.fs.relpath(session.repo.root, name)
        if path and session.snap then
          if session.snap.info[path] then panel.render(session) end
          review.render_source(session)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufReadPost', {
    group = group, callback = function(event)
      local name = vim.api.nvim_buf_get_name(event.buf)
      for _, session in pairs(sessions) do
        if session.snap and vim.fs.relpath(session.repo.root, name) then review.render_source(session) end
      end
    end,
  })
end

require('git_workbench.operations').register(actions, {
  run = run, refresh = refresh, input = input, select = select, confirm = confirm, notice = notice, content = content,
  current_row = current_row, edit_source = edit_source, push = push_view,
  config = function() return config end,
  repositories = repository_paths, checks = run_checks,
  refresh_all = function() for _, session in pairs(sessions) do refresh_later(session) end end,
})

return M
