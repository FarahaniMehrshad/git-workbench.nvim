local fs = require('git_workbench.fs')
local M = { executable = 'git' }

function M.task(fn, done)
  local thread = coroutine.create(function()
    local ok, result = xpcall(fn, function(err) return tostring(err) end)
    done(ok, result)
  end)
  local ok, err = coroutine.resume(thread)
  if not ok then error(err, 0) end
end

function M.process(argv, options)
  local thread = coroutine.running()
  assert(thread, 'Git Workbench subprocesses require a task')
  vim.system(argv, options, function(result)
    vim.schedule(function()
      local ok, err = coroutine.resume(thread, result)
      if not ok then vim.notify(tostring(err), vim.log.levels.ERROR) end
    end)
  end)
  return coroutine.yield()
end

function M.error(result)
  local message = vim.trim(result.stderr or '')
  return message ~= '' and message or vim.trim(result.stdout or '') ~= '' and vim.trim(result.stdout)
    or ('Git exited with code ' .. result.code)
end

function M.run(repo, args, options)
  options = options or {}
  local env = vim.tbl_extend('force', { GIT_OPTIONAL_LOCKS = '0' }, options.env or {})
  local argv = { M.executable, '--literal-pathspecs' }
  vim.list_extend(argv, args)
  local result = M.process(argv, { cwd = repo.root, env = env, stdin = options.stdin })
  if result.code ~= 0 and not options.allow_failure then error(M.error(result), 0) end
  return result.stdout or '', result
end

function M.line(value)
  return (value:gsub('\r?\n$', ''))
end

function M.records(value)
  local records = vim.split(value, '\0', { plain = true })
  if records[#records] == '' then table.remove(records) end
  return records
end

function M.discover(path)
  local cwd = { root = path }
  local root, gitdir, index, objects, format
  if not (vim.env.GIT_DIR or vim.env.GIT_COMMON_DIR or vim.env.GIT_INDEX_FILE or vim.env.GIT_OBJECT_DIRECTORY) then
    local output = M.run(cwd, {
      'rev-parse', '--path-format=absolute', '--show-toplevel', '--absolute-git-dir',
      '--git-path', 'index', '--git-path', 'objects', '--show-object-format',
    })
    local values = vim.split(M.line(output), '\n', { plain = true })
    if #values == 5 then root, gitdir, index, objects, format = unpack(values) end
  end
  if not root then
    -- Resolve relative Git overrides from the worktree root. Separate calls also handle newline characters in paths.
    root = M.line(M.run(cwd, { 'rev-parse', '--show-toplevel' }))
    local worktree = { root = vim.uv.fs_realpath(root) or root }
    gitdir = M.line(M.run(worktree, { 'rev-parse', '--absolute-git-dir' }))
    index = M.line(M.run(worktree, { 'rev-parse', '--path-format=absolute', '--git-path', 'index' }))
    objects = M.line(M.run(worktree, { 'rev-parse', '--path-format=absolute', '--git-path', 'objects' }))
    format = M.line(M.run(worktree, { 'rev-parse', '--show-object-format' }))
    root = worktree.root
  end
  local repo = { root = vim.uv.fs_realpath(root) or root, gitdir = gitdir, index = index, objects = objects, format = format }
  repo.zero = string.rep('0', repo.format == 'sha256' and 64 or 40)
  return repo
end

function M.head(repo)
  local oid = M.line(M.run(repo, { 'rev-parse', '--verify', 'HEAD' }, { allow_failure = true }))
  local ref = M.line(M.run(repo, { 'symbolic-ref', '-q', 'HEAD' }, { allow_failure = true }))
  return { oid = oid ~= '' and oid or nil, ref = ref ~= '' and ref or 'HEAD' }
end

function M.operation(repo)
  for _, name in ipairs({ 'MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply' }) do
    if fs.exists(fs.join(repo.gitdir, name)) then return name end
  end
end

function M.index_entries(repo, env)
  local entries, conflicts = {}, {}
  for _, record in ipairs(M.records(M.run(repo, { 'ls-files', '--stage', '-z' }, { env = env }))) do
    local mode, oid, stage, path = record:match('^(%d+) (%x+) (%d)\t(.*)$')
    if stage == '0' then
      entries[path] = { mode = mode, oid = oid }
    else
      conflicts[path] = conflicts[path] or {}
      conflicts[path][tonumber(stage)] = { mode = mode, oid = oid }
    end
  end
  return entries, conflicts
end

function M.tree_entries(repo, ref)
  local entries = {}
  if not ref then return entries end
  for _, record in ipairs(M.records(M.run(repo, { 'ls-tree', '-r', '-z', ref }))) do
    local mode, oid, path = record:match('^(%d+) %S+ (%x+)\t(.*)$')
    entries[path] = { mode = mode, oid = oid }
  end
  return entries
end

function M.same(a, b)
  return a == b or a ~= nil and b ~= nil and a.mode == b.mode and a.oid == b.oid
end

function M.update_index(repo, env, entries)
  local input = {}
  local paths = vim.tbl_keys(entries)
  table.sort(paths, function(a, b)
    local delete_a, delete_b = entries[a] == false, entries[b] == false
    if delete_a == delete_b then return a < b end
    return delete_a
  end)
  for _, path in ipairs(paths) do
    local entry = entries[path]
    input[#input + 1] = (entry and entry.mode or '0') .. ' ' .. (entry and entry.oid or repo.zero) .. '\t' .. path .. '\0'
  end
  if #input > 0 then M.run(repo, { 'update-index', '-z', '--index-info' }, { env = env, stdin = table.concat(input) }) end
end

function M.blobs(repo, entries, env, max_bytes)
  local ids, seen = {}, {}
  for _, entry in pairs(entries) do
    if entry and entry.mode ~= '160000' and not seen[entry.oid] then
      ids[#ids + 1] = entry.oid
      seen[entry.oid] = true
    end
  end
  if #ids == 0 then return {} end
  local arguments = table.concat(ids, '\n') .. '\n'
  if max_bytes then
    local sizes = M.run(repo, { 'cat-file', '--batch-check=%(objectname) %(objectsize)' }, { env = env, stdin = arguments })
    ids = {}
    for oid, size in sizes:gmatch('(%x+) (%d+)\n') do
      if tonumber(size) <= max_bytes then ids[#ids + 1] = oid end
    end
    if #ids == 0 then return {} end
    arguments = table.concat(ids, '\n') .. '\n'
  end
  local output = M.run(repo, { 'cat-file', '--batch' }, { env = env, stdin = arguments })
  local blobs, position = {}, 1
  for _, expected in ipairs(ids) do
    local newline = assert(output:find('\n', position, true), 'Incomplete Git blob response')
    local oid, size = output:sub(position, newline - 1):match('^(%x+) blob (%d+)$')
    assert(oid == expected and size, 'Unexpected Git blob response')
    position = newline + tonumber(size) + 2
    blobs[oid] = output:sub(newline + 1, position - 2)
  end
  return blobs
end

return M
