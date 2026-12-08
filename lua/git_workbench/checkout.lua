local git = require('git_workbench.git')
local M = {}
local english = { LC_ALL = 'C', LANGUAGE = 'C' }

local function saved_buffers(repo)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= '' and vim.bo[buf].buftype == '' and vim.bo[buf].modified and vim.fs.relpath(repo.root, name) then
      error('Save this open file before checking out a branch: ' .. vim.fn.strtrans(name), 0)
    end
  end
end

function M.switch(repo, args, expected)
  local before = git.head(repo)
  if expected and not vim.deep_equal(expected, before) then
    error('The current branch changed. Open the branch picker and try again.', 0)
  end
  saved_buffers(repo)
  local _, result = git.run(repo, args, { allow_failure = true, env = english })
  local head = git.head(repo)
  return {
    result = result,
    head = head,
    blocked = result.code ~= 0 and vim.deep_equal(before, head)
      and (result.stderr or ''):find('Your local changes to the following files would be overwritten by checkout:', 1, true) ~= nil
      and not (result.stderr or ''):find('untracked working tree files', 1, true),
  }
end

local function find_stash(repo, label)
  local rows = git.records(git.run(repo, { 'stash', 'list', '-z', '--format=%gd%x00%H%x00%gs' }))
  for i = 1, #rows, 3 do
    if vim.endswith(rows[i + 2], ': ' .. label) then return rows[i], rows[i + 1] end
  end
end

function M.smart(repo, args, before, name)
  local label = ('Git Workbench Smart Checkout to %s (%d-%s)'):format(name, vim.uv.os_getpid(), vim.uv.hrtime())
  saved_buffers(repo)
  local _, saved = git.run(repo, { 'stash', 'push', '--message', label }, { allow_failure = true })
  local _, oid = find_stash(repo, label)
  if saved.code ~= 0 or not oid then
    local message = saved.code ~= 0 and git.error(saved) or 'Git did not create a stash for the tracked changes.'
    if oid then message = message .. '\nSaved changes are in Git stash ' .. oid:sub(1, 12) .. '.' end
    error(message, 0)
  end

  local ok, switched = pcall(M.switch, repo, args, before)
  if not ok then
    error(tostring(switched) .. '\nSaved changes are in Git stash ' .. oid:sub(1, 12) .. '.', 0)
  end
  local _, applied = git.run(repo, { 'stash', 'apply', '--index', oid }, { allow_failure = true, env = english })
  if applied.code ~= 0 and (applied.stderr or ''):find('conflicts in index. Try without --index.', 1, true) then
    _, applied = git.run(repo, { 'stash', 'apply', oid }, { allow_failure = true, env = english })
    switched.warning = 'Git reapplied the changes without restoring their original staging.'
  end
  switched.blocked = false
  if applied.code ~= 0 then
    switched.warning = 'Git kept the Smart Checkout stash (' .. oid:sub(1, 12) .. ').\n' .. git.error(applied)
    switched.conflicts = git.run(repo, { 'ls-files', '--unmerged', '-z' }) ~= ''
    return switched
  end

  local selector, current_oid = find_stash(repo, label)
  if selector and current_oid == oid then
    local _, dropped = git.run(repo, { 'stash', 'drop', selector }, { allow_failure = true })
    if dropped.code ~= 0 then
      switched.warning = (switched.warning and switched.warning .. '\n' or '')
        .. 'Changes were reapplied. Git kept the Smart Checkout stash (' .. oid:sub(1, 12) .. ').'
    end
  end
  return switched
end

return M
