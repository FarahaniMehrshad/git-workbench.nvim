vim.opt.runtimepath:prepend(vim.fn.getcwd())
local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local workbench = require('git_workbench')
local dir = fs.temp(vim.fn.fnamemodify(vim.fn.tempname(), ':h'))
local errors = {}
vim.notify = function(message, level)
  if level == vim.log.levels.ERROR then errors[#errors + 1] = message end
end

local function shell(args, cwd, env)
  local result = vim.system(vim.list_extend({ 'git' }, args), { cwd = cwd or dir, env = env }):wait()
  assert(result.code == 0, git.error(result))
  return result.stdout
end

local function buffer(suffix)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.endswith(vim.api.nvim_buf_get_name(buf), '/' .. suffix) then return win, buf end
  end
end

local function line(buf, needle)
  for index, text in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if text:find(needle, 1, true) then return index end
  end
end

local function wait_for(fn)
  assert(vim.wait(30000, function() return #errors > 0 or fn() end, 10), 'UI operation timed out')
  assert(#errors == 0, table.concat(errors, '\n'))
end

local function key(buf, lhs)
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do
    if vim.keycode(map.lhs) == vim.keycode(lhs) then map.callback(); return end
  end
  error('Missing mapping ' .. lhs)
end

local ok, failure = xpcall(function()
  shell({ 'init', '-b', 'main' })
  shell({ 'config', 'user.name', 'UI Test' })
  shell({ 'config', 'user.email', 'ui@example.invalid' })
  shell({ 'config', 'core.autocrlf', 'false' })
  local path = fs.join(dir, 'code.txt')
  assert(fs.write(path, 'old\n'))
  shell({ 'add', '--', 'code.txt' })
  shell({ 'commit', '-m', 'base' })
  assert(fs.write(path, 'new\n'))
  workbench.setup({ state_dir = fs.join(dir, '.git', 'test-state') })
  vim.cmd.runtime('plugin/git-workbench.lua')
  vim.api.nvim_cmd({ cmd = 'edit', args = { path } }, {})
  vim.cmd('GitWorkbench')
  wait_for(function()
    local _, buf = buffer('changes')
    return buf and line(buf, 'code.txt') ~= nil
  end)
  local panel, buf = buffer('changes')
  vim.api.nvim_set_current_win(panel)
  vim.api.nvim_win_set_cursor(panel, { line(buf, 'code.txt'), 0 })
  key(buf, '<CR>')
  local diff_win, diff_buf = buffer('diff')
  assert(diff_win and line(diff_buf, '+new'), 'Missing diff content')
  vim.api.nvim_win_set_cursor(diff_win, { line(diff_buf, '@@'), 0 })
  key(diff_buf, '<Space>')
  assert(line(buf, '[x] M code.txt'), 'Working-tree selection did not update')
  key(diff_buf, 'c')
  wait_for(function() return buffer('message') ~= nil end)
  local _, message = buffer('message')
  vim.api.nvim_buf_set_lines(message, 0, -1, false, { 'from Neovim' })
  key(message, '<C-S>')
  wait_for(function() return line(buf, 'Working tree clean') ~= nil end)
  assert(git.line(shell({ 'log', '-1', '--format=%s' })) == 'from Neovim')
  assert(shell({ 'show', 'HEAD:code.txt' }) == 'new\n')
  vim.cmd('GitWorkbench log')
  wait_for(function()
    local _, history = buffer('history')
    return history and line(history, 'from Neovim') ~= nil
  end)

  local other = fs.join(dir, '.git', 'second-repo')
  vim.fn.mkdir(other, 'p')
  shell({ 'init', '-b', 'main' }, other)
  shell({ 'config', 'user.name', 'Second UI Test' }, other)
  shell({ 'config', 'user.email', 'second@example.invalid' }, other)
  assert(fs.write(path, 'another edit\n'))
  assert(fs.write(fs.join(other, 'another.txt'), 'second repository\n'))
  local state_dir = fs.join(dir, '.git', 'test-state')
  workbench.setup({ state_dir = state_dir, repositories = { other } })
  local ready = false
  git.task(function()
    local snapshot = require('git_workbench.snapshot')
    local state = require('git_workbench.state')
    for _, root in ipairs({ dir, other }) do
      local repo = git.discover(root)
      local data, snap = state.open(repo, state_dir), snapshot.read(repo)
      state.attach(snap, data)
      for _, file in ipairs(snap.files) do
        for _, atom in ipairs(file.atoms or {}) do atom.checked = true end
      end
      state.collect(snap, data)
      state.save(repo, data)
    end
  end, function(task_ok, err)
    if not task_ok then errors[#errors + 1] = err end
    ready = true
  end)
  wait_for(function() return ready end)
  vim.cmd('GitWorkbench commit-repositories')
  wait_for(function()
    local _, batch = buffer('repository-commit')
    return batch and line(batch, 'second-repo') ~= nil
  end)
  local _, batch = buffer('repository-commit')
  key(batch, 'c')
  local _, batch_message = buffer('repository-message')
  vim.api.nvim_buf_set_lines(batch_message, 0, -1, false, { 'commit across roots' })
  local old_select = vim.ui.select
  vim.ui.select = function(items, _, callback) callback(items[2]) end
  key(batch_message, '<C-S>')
  vim.ui.select = old_select
  wait_for(function() return buffer('repository-results') ~= nil end)
  local _, result = buffer('repository-results')
  local output = table.concat(vim.api.nvim_buf_get_lines(result, 0, -1, false), '\n')
  assert(git.line(shell({ 'log', '-1', '--format=%s' })) == 'commit across roots', output)
  assert(git.line(shell({ 'log', '-1', '--format=%s' }, other)) == 'commit across roots', output)

  local delete_repo = fs.join(dir, '.git', 'delete-repo')
  assert(vim.fn.mkdir(delete_repo) == 1)
  shell({ 'init', '-b', 'main' }, delete_repo)
  local tracked = fs.join(delete_repo, 'tracked.txt')
  assert(fs.write(tracked, 'tracked\n'))
  shell({ 'add', '--', 'tracked.txt' }, delete_repo)
  shell({ '-c', 'user.name=UI Test', '-c', 'user.email=ui@example.invalid', 'commit', '-m', 'base' }, delete_repo)
  assert(fs.write(tracked, 'tracked edit to keep\n'))

  local first, second = 'delete [first].txt', 'delete second.txt'
  local checked, keep, staged = 'checked.txt', 'keep.txt', 'stage-first.txt'
  for _, name in ipairs({ first, second, checked, keep, staged }) do
    assert(fs.write(fs.join(delete_repo, name), name .. '\n'))
  end
  vim.cmd.tabnew()
  vim.api.nvim_cmd({ cmd = 'edit', args = { tracked } }, {})
  vim.cmd.GitWorkbench()
  wait_for(function()
    local _, changes = buffer('changes')
    return changes and line(changes, second) and line(changes, staged)
  end)
  local delete_panel, delete_buf = buffer('changes')

  local function at(name)
    vim.api.nvim_set_current_win(delete_panel)
    vim.api.nvim_win_set_cursor(delete_panel, { assert(line(delete_buf, name)), 0 })
  end

  local function deletion_prompt()
    local prompt = vim.api.nvim_get_current_buf()
    assert(line(prompt, 'Confirm deletion'), 'Delete did not open a confirmation')
    return prompt
  end

  local function choose_deletion(number)
    local prompt = deletion_prompt()
    key(prompt, number)
    key(prompt, '<CR>')
  end

  at(first)
  key(delete_buf, '<Del>')
  assert(line(deletion_prompt(), first))
  choose_deletion('1')
  assert(fs.exists(fs.join(delete_repo, first)), 'Cancel deleted a file')

  at(second)
  vim.api.nvim_feedkeys(vim.keycode('Vk<Del>'), 'mx', false)
  local visual_prompt = deletion_prompt()
  assert(line(visual_prompt, first) and line(visual_prompt, second))
  assert(not line(visual_prompt, checked), 'Prompt included an unselected file')
  choose_deletion('2')
  wait_for(function() return not line(delete_buf, first) and not line(delete_buf, second) end)
  assert(not fs.exists(fs.join(delete_repo, first)) and not fs.exists(fs.join(delete_repo, second)))

  at(checked)
  local added_during_refresh = 'refresh-only.txt'
  assert(fs.write(fs.join(delete_repo, added_during_refresh), 'discovered during refresh\n'))
  key(delete_buf, 'r')
  key(delete_buf, '<Space>')
  assert(line(delete_buf, '[x] ? ' .. checked), 'Checkbox was blocked by the refresh')
  wait_for(function() return line(delete_buf, added_during_refresh) end)
  assert(line(delete_buf, '[x] ? ' .. checked), 'Refresh lost a selection made while it was running')
  at('Unversioned Files')
  key(delete_buf, '<Del>')
  local checked_prompt = deletion_prompt()
  assert(line(checked_prompt, checked) and not line(checked_prompt, keep))
  choose_deletion('2')
  wait_for(function() return not line(delete_buf, checked) end)
  assert(not fs.exists(fs.join(delete_repo, checked)) and fs.exists(fs.join(delete_repo, keep)))
  assert(fs.read(tracked) == 'tracked edit to keep\n')

  at(staged)
  key(delete_buf, '<Del>')
  assert(line(deletion_prompt(), staged))
  shell({ 'add', '--', staged }, delete_repo)
  choose_deletion('2')
  assert(vim.wait(10000, function() return #errors > 0 end, 10), 'Stale deletion was not reported')
  assert(table.remove(errors):find('File status or contents changed', 1, true))
  assert(fs.exists(fs.join(delete_repo, staged)), 'A newly staged file was deleted')
  wait_for(function()
    local staged_row = line(delete_buf, staged)
    return staged_row and staged_row < line(delete_buf, 'Unversioned Files')
  end)
  shell({ 'branch', 'older-local' }, delete_repo, { GIT_COMMITTER_DATE = '2025-02-01T10:00:00Z' })
  shell({ 'branch', 'topic/newer-local' }, delete_repo, { GIT_COMMITTER_DATE = '2025-03-01T10:00:00Z' })
  shell({ 'branch', '-c', 'older-local', 'copied-local' }, delete_repo, { GIT_COMMITTER_DATE = '2025-04-01T10:00:00Z' })
  shell({ 'branch', '-m', 'older-local', 'renamed-local' }, delete_repo, { GIT_COMMITTER_DATE = '2025-05-01T10:00:00Z' })
  local latest = git.line(shell({
    '-c', 'user.name=UI Test', '-c', 'user.email=ui@example.invalid',
    'commit-tree', 'HEAD^{tree}', '-p', 'HEAD', '-m', 'latest commit',
  }, delete_repo))
  shell({ 'update-ref', '-m', 'commit: latest commit', 'refs/heads/renamed-local', latest }, delete_repo)
  shell({ '-c', 'core.logAllRefUpdates=false', 'branch', 'without-reflog' }, delete_repo)
  shell({ 'update-ref', 'refs/remotes/origin/remote-only', 'HEAD' }, delete_repo)
  shell({ 'tag', 'tag-only' }, delete_repo)

  vim.cmd.GitWorkbench('recent-branches')
  wait_for(function() return buffer('recent-branches') ~= nil end)
  local recent_win, recent = buffer('recent-branches')
  local copied_row = assert(line(recent, 'copied-local'), 'Copied branch was missing')
  local newer_row = assert(line(recent, 'topic/newer-local'), 'Recent branch was missing')
  local renamed_row = assert(line(recent, 'renamed-local'), 'Renamed branch was missing')
  local unknown_row = assert(line(recent, 'Creation date unknown  without-reflog'), 'Missing date was not labeled')
  assert(copied_row < newer_row and newer_row < renamed_row and renamed_row < unknown_row,
    'Local branches were not ordered by creation date')
  assert(not line(recent, 'remote-only') and not line(recent, 'tag-only'), 'Non-local refs appeared in recent branches')

  vim.api.nvim_set_current_win(recent_win)
  vim.api.nvim_win_set_cursor(recent_win, { renamed_row, 0 })
  vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
  wait_for(function()
    local text = vim.api.nvim_buf_get_lines(recent, renamed_row - 1, renamed_row, false)[1]
    return text:match('^%*.* renamed%-local$') and line(delete_buf, 'renamed-local')
  end)
  assert(git.line(shell({ 'branch', '--show-current' }, delete_repo)) == 'renamed-local')
  assert(fs.read(tracked) == 'tracked edit to keep\n', 'Switch lost an unrelated working tree edit')
  assert(line(delete_buf, staged), 'Switch lost a staged file from the Changes panel')

  local layout_repo = fs.join(dir, '.git', 'layout-repo')
  assert(vim.fn.mkdir(layout_repo) == 1)
  shell({ 'init', '-b', 'main' }, layout_repo)
  local editor_file = fs.join(layout_repo, 'editor.txt')
  assert(fs.write(editor_file, 'code\n'))
  local function sidebar_width() return math.floor(vim.o.columns / 5) end
  workbench.setup({ state_dir = state_dir, width = sidebar_width })

  vim.cmd.tabnew()
  vim.api.nvim_cmd({ cmd = 'edit', args = { editor_file } }, {})
  local editor = vim.api.nvim_get_current_win()
  vim.cmd.GitWorkbench()
  wait_for(function()
    local _, changes = buffer('changes')
    return changes and line(changes, 'editor.txt')
  end)
  local changes = buffer('changes')
  local sidebar = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { split = 'left', win = -1 })
  vim.wo[sidebar].winfixwidth = true
  vim.api.nvim_win_set_width(sidebar, sidebar_width())
  vim.api.nvim_set_current_win(editor)
  wait_for(function() return vim.api.nvim_win_get_position(changes)[2] == 0 end)
  assert(vim.api.nvim_get_current_win() == editor, 'Docking the Changes panel stole editor focus')
  assert(vim.api.nvim_win_get_width(changes) == sidebar_width(), 'Changes panel ignored the configured width')
  assert(vim.api.nvim_win_get_width(editor) > vim.o.columns / 2, ('The editor only has %d of %d columns')
    :format(vim.api.nvim_win_get_width(editor), vim.o.columns))
end, debug.traceback)

local clean, cleanup_error = pcall(fs.remove, dir)
assert(ok, failure)
assert(clean, cleanup_error)
print('Git Workbench UI tests passed')
