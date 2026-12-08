local fs = require('git_workbench.fs')
local uv = vim.uv
local M = { default_list = 'changes', unversioned = 'unversioned' }

local function new()
  return {
    version = 1, revision = 0, serial = 0, active = M.default_list, mode = 'changes',
    lists = { { id = M.default_list, name = 'Changes', description = '' } },
    files = {}, drafts = {}, history = {},
  }
end

function M.open(repo, state_dir)
  local key = fs.digest(repo.gitdir)
  local directory = state_dir or fs.join(vim.fn.stdpath('state'), 'git-workbench')
  vim.fn.mkdir(directory, 'p', 448)
  repo.state_path = fs.join(directory, key .. '.mpack')
  return M.load(repo)
end

local function read(repo)
  local bytes, err, code = fs.read(repo.state_path)
  if not bytes and code ~= 'ENOENT' then error(err, 0) end
  return bytes
end

local function decode(repo, bytes)
  if not bytes then return new() end
  local ok, data = pcall(vim.mpack.decode, bytes)
  if not ok or type(data) ~= 'table' or data.version ~= 1 then
    error('Cannot read Git Workbench state at ' .. repo.state_path, 0)
  end
  return data
end

function M.load(repo)
  local bytes = read(repo)
  local data = decode(repo, bytes)
  repo.state_bytes, repo.state_revision = bytes, data.revision
  return data
end

function M.save(repo, state, changed)
  local lock = repo.state_path .. '.lock'
  local pid = tonumber((fs.read(lock)))
  if pid and not fs.alive(pid) then uv.fs_unlink(lock) end
  local candidate = lock .. '-' .. uv.os_getpid() .. '-' .. uv.hrtime()
  assert(fs.write(candidate, tostring(uv.os_getpid()), 'wx'))
  local locked, err = uv.fs_link(candidate, lock)
  uv.fs_unlink(candidate)
  if not locked then error('Changelist state is locked: ' .. tostring(err), 0) end
  local ok, failure = pcall(function()
    local bytes = read(repo)
    local revision = changed and bytes == repo.state_bytes and repo.state_revision
    local old
    if not revision then
      old = decode(repo, bytes)
      revision = old.revision
    end
    if revision ~= state.revision then error('Changelists changed in another Neovim session. Refresh and retry.', 0) end
    if not changed and vim.deep_equal(old, state) then return end
    state.revision = revision + 1
    local payload = vim.mpack.encode(state)
    local saved, write_error = fs.atomic(repo.state_path, payload)
    if not saved then
      state.revision = revision
      error(write_error, 0)
    end
    repo.state_bytes, repo.state_revision = payload, state.revision
  end)
  uv.fs_unlink(lock)
  if not ok then error(failure, 0) end
end

local function unique(records, field)
  local by_value = {}
  for index, record in ipairs(records) do
    local value = record[field]
    by_value[value] = by_value[value] == nil and index or false
  end
  return by_value
end

local function match(atoms, previous)
  local matched, used = {}, {}
  for _, field in ipairs({ 'identity', 'hash', 'slot' }) do
    local old_keys, new_keys = unique(previous, field), unique(atoms, field)
    for key, index in pairs(new_keys) do
      local old_index = old_keys[key]
      if index and old_index and not matched[index] and not used[old_index] then
        matched[index], used[old_index] = previous[old_index], true
      end
    end
  end
  return matched
end

function M.attach(snapshot, state)
  for _, file in ipairs(snapshot.files) do
    local previous = state.files[file.path] or state.files[file.old_path] or {}
    local atoms = file.atoms or {}
    for _, atom in ipairs(atoms) do atom.identity = atom.hash .. ':' .. atom.slot end
    local matched = match(atoms, previous)
    local known_list = file.untracked and M.unversioned or state.active
    for index, atom in ipairs(atoms) do
      local old = matched[index]
      atom.list = old and old.list or known_list
      atom.checked = old and old.checked or false
      if not file.untracked and atom.list == M.unversioned then atom.list = state.active end
    end
  end
end

function M.collect(snapshot, state, omit)
  local files = {}
  for _, file in ipairs(snapshot.files) do
    for _, atom in ipairs(file.atoms or {}) do
      if not omit or not omit(atom) then
        files[file.path] = files[file.path] or {}
        table.insert(files[file.path], { identity = atom.identity, hash = atom.hash, slot = atom.slot,
          list = atom.list, checked = atom.checked })
      end
    end
  end
  state.files = files
end

function M.find(state, id)
  for _, list in ipairs(state.lists) do
    if list.id == id then return list end
  end
end

function M.name(state, id)
  local list = M.find(state, id)
  return list and list.name or 'Unversioned Files'
end

function M.rename(state, list, name, description)
  name = vim.trim(name)
  if name == '' or name:find('[\r\n]') then error('Enter a changelist name.', 0) end
  for _, other in ipairs(state.lists) do
    if other ~= list and other.name == name then error('A changelist already has that name.', 0) end
  end
  list.name, list.description = name, description or ''
end

function M.create(state, name, description)
  state.serial = state.serial + 1
  local list = { id = tostring(state.serial) }
  M.rename(state, list, name, description)
  state.lists[#state.lists + 1] = list
  return list
end

function M.delete(snapshot, state, id)
  if id == M.default_list then error('The default changelist cannot be deleted.', 0) end
  for index, list in ipairs(state.lists) do
    if list.id == id then table.remove(state.lists, index) break end
  end
  if state.active == id then state.active = M.default_list end
  state.drafts[id] = nil
  for _, file in ipairs(snapshot.files) do
    for _, atom in ipairs(file.atoms or {}) do
      if atom.list == id then atom.list = state.active end
    end
  end
end

function M.record_message(state, message, draft)
  for i = #state.history, 1, -1 do
    if state.history[i] == message then table.remove(state.history, i) end
  end
  table.insert(state.history, 1, message)
  if #state.history > 30 then table.remove(state.history) end
  state.drafts[draft or state.active] = nil
end

return M
