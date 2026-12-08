local diff = require('git_workbench.diff')
local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local M = {}

local function split_prefix(record, count)
  local fields, offset = {}, 1
  for _ = 1, count do
    local finish = assert(record:find(' ', offset, true), 'Invalid Git status record')
    fields[#fields + 1] = record:sub(offset, finish - 1)
    offset = finish + 1
  end
  return fields, record:sub(offset)
end

function M.status(repo, ignored, with_head)
  local args = { 'status', '--porcelain=v2', '-z', '--untracked-files=all', '--find-renames' }
  if ignored then args[#args + 1] = '--ignored=matching' end
  if with_head then vim.list_extend(args, { '--branch', '--no-ahead-behind' }) end
  local records, paths = git.records(git.run(repo, args)), {}
  local oid, branch
  local index = 1
  while index <= #records do
    local record = records[index]
    local kind = record:sub(1, 1)
    if kind == '#' then
      oid = record:match('^# branch%.oid (%x+)$') or oid
      branch = record:match('^# branch%.head (.+)$') or branch
    elseif kind == '?' or kind == '!' then
      local path = record:sub(3)
      paths[path] = paths[path] or {}
      paths[path][kind == '?' and 'untracked' or 'ignored'] = true
    else
      local fields, path = split_prefix(record, ({ ['1'] = 8, ['2'] = 9, u = 10 })[kind])
      paths[path] = paths[path] or {}
      paths[path].xy = fields[2]
      if kind == '2' then
        index = index + 1
        paths[records[index]] = paths[records[index]] or { xy = fields[2] }
      end
    end
    index = index + 1
  end
  if not with_head then return paths end
  if not branch or branch == '(detached)' or vim.startswith(branch, 'refs/') then
    return paths, git.head(repo)
  end
  return paths, { oid = oid, ref = 'refs/heads/' .. branch }
end

local function worktree_entries(repo, directory, head, base, info, conflicts)
  local paths = {}
  for path, details in pairs(info) do
    if not details.ignored and not conflicts[path] and (base[path] or vim.uv.fs_lstat(fs.join(repo.root, path))) then
      paths[#paths + 1] = path
    end
  end
  if #paths == 0 then return base, {}, {} end

  local object_dir = fs.join(directory, 'objects')
  assert(vim.fn.mkdir(fs.join(object_dir, 'info'), 'p') == 1)
  assert(fs.write(fs.join(object_dir, 'info', 'alternates'), repo.objects .. '\n'))
  local env = { GIT_INDEX_FILE = fs.join(directory, 'work-index'), GIT_OBJECT_DIRECTORY = object_dir }
  git.run(repo, head.oid and { 'read-tree', head.oid } or { 'read-tree', '--empty' }, { env = env })
  git.run(repo, { 'add', '-A', '--sparse', '--pathspec-from-file=-', '--pathspec-file-nul' }, {
    env = env, stdin = table.concat(paths, '\0') .. '\0',
  })

  local work = vim.tbl_extend('force', {}, base)
  local renamed, sources = {}, {}
  local args = { 'diff', '--cached', '--raw', '--no-abbrev', '-z', '--find-renames', '--ignore-submodules=none' }
  if head.oid then args[#args + 1] = head.oid end
  args[#args + 1] = '--'
  local changes = git.records(git.run(repo, args, { env = env }))
  local pos = 1
  while pos <= #changes do
    local mode, oid, kind = changes[pos]:match('^:%d+ (%d+) %x+ (%x+) (%u)%d*$')
    assert(mode, 'Invalid Git raw diff record')
    local source, path = changes[pos + 1], changes[pos + 1]
    if kind == 'R' or kind == 'C' then
      path = changes[pos + 2]
      if kind == 'R' then
        renamed[path], sources[source], work[source] = source, true, nil
      end
      pos = pos + 3
    else
      pos = pos + 2
    end
    work[path] = mode ~= '000000' and { mode = mode, oid = oid } or nil
  end
  return work, renamed, sources, env
end

function M.capture(repo, directory, options)
  options = options or {}
  local previous = options.previous
  local index_id = fs.fingerprint(repo.index)
  local info, head = M.status(repo, options.ignored, true)
  local base = previous and previous.head.oid == head.oid and previous.base or git.tree_entries(repo, head.oid)
  local staged, conflicts
  if previous and previous.index_id == index_id then
    staged, conflicts = previous.staged, previous.conflicts
  else
    staged, conflicts = git.index_entries(repo)
  end
  local work, renamed, sources, env = worktree_entries(repo, directory, head, base, info, conflicts)

  local files, missing, blobs = {}, {}, {}
  local max_bytes = options.max_diff_bytes or 2 * 1024 * 1024
  local cached = previous and previous.max_diff_bytes == max_bytes and previous.blobs or {}
  local function need_blob(entry)
    if not entry or entry.mode == '160000' then return end
    local text = cached[entry.oid]
    if text ~= nil then
      blobs[entry.oid] = text
    else
      missing[#missing + 1] = entry
    end
  end
  for path, details in pairs(info) do
    if not sources[path] then
      local old_path = renamed[path]
      local file = {
        path = path, old_path = old_path, base = base[old_path or path], work = work[path],
        staged = staged[path], status = details.xy or (details.ignored and '!!' or '??'),
        untracked = details.untracked and not old_path and not base[path],
      }
      if conflicts[path] then
        file.problem, file.conflict = 'conflict', conflicts[path]
      elseif details.ignored then
        file.problem = 'ignored'
      elseif not old_path and git.same(file.base, file.work) then
        file.problem = 'index-only'
      end
      files[#files + 1] = file
      if not file.problem then
        need_blob(file.base)
        need_blob(file.work)
      end
    end
  end
  for oid, contents in pairs(git.blobs(repo, missing, env, max_bytes)) do blobs[oid] = contents end
  table.sort(files, function(a, b) return a.path < b.path end)
  for _, file in ipairs(files) do
    file.old_text = not file.base and '' or blobs[file.base.oid]
    file.new_text = not file.work and '' or blobs[file.work.oid]
    diff.fragments(file)
  end
  if not vim.deep_equal(head, git.head(repo)) or index_id ~= fs.fingerprint(repo.index) then
    error('HEAD or the index changed during refresh. Refresh again to review the current changes.', 0)
  end
  return { head = head, index_id = index_id, files = files, base = base, staged = staged, work = work,
    conflicts = conflicts, env = env, info = info, blobs = blobs, max_diff_bytes = max_bytes }
end

function M.read(repo, options)
  local directory = fs.temp(repo.gitdir)
  local ok, result = pcall(M.capture, repo, directory, options)
  fs.remove(directory)
  if not ok then error(result, 0) end
  result.env = nil
  return result
end

return M
