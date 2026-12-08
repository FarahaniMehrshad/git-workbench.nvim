local diff = require('git_workbench.diff')
local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local snapshot = require('git_workbench.snapshot')
local uv = vim.uv
local M = {}

local function journal_path(repo)
  return fs.join(repo.gitdir, 'git-workbench-transaction')
end

local function acquire_index_lock(repo, candidate)
  local lock = repo.index .. '.lock'
  local deadline = uv.hrtime() + 2000000000
  while true do
    local installed, err, code = uv.fs_link(candidate, lock)
    if installed or code ~= 'EEXIST' then return installed, err end
    if uv.hrtime() >= deadline then
      return nil, 'Git index is locked at ' .. lock
        .. '. Finish the other Git operation and retry. If Git has stopped, check for a stale lock.'
    end
    local thread = coroutine.running()
    vim.defer_fn(function()
      local ok, failure = coroutine.resume(thread)
      if not ok then vim.notify(tostring(failure), vim.log.levels.ERROR) end
    end, 100)
    coroutine.yield()
  end
end

local function discard(repo, journal)
  if fs.same_file(journal.index_file, repo.index .. '.lock') then assert(uv.fs_unlink(repo.index .. '.lock')) end
  assert(uv.fs_unlink(journal_path(repo)))
  fs.remove(journal.directory)
end

function M.recover(repo)
  local bytes, err, code = fs.read(journal_path(repo))
  if not bytes then
    if code == 'ENOENT' then return end
    error(err, 0)
  end
  local journal = vim.mpack.decode(bytes)
  if type(journal) ~= 'table' or type(journal.directory) ~= 'string'
    or vim.fs.normalize(vim.fs.dirname(journal.directory)) ~= vim.fs.normalize(repo.gitdir)
    or not vim.fs.basename(journal.directory):match('^git%-workbench%-%w+$')
    or journal.index_file ~= fs.join(journal.directory, 'final-index') then
    error('The pending commit journal has an invalid scratch directory.', 0)
  end
  if fs.alive(journal.pid) then error('A selective commit is running in another Git Workbench session.', 0) end
  if journal.index ~= repo.index then error('The pending commit used a different Git index.', 0) end
  local head, index_id = git.head(repo), fs.fingerprint(repo.index)
  if head.ref == journal.ref and head.oid == journal.new then
    if index_id == journal.before then
      local lock = repo.index .. '.lock'
      if not fs.same_file(journal.index_file, lock) then
        assert(acquire_index_lock(repo, journal.index_file))
        local current = git.head(repo)
        if not vim.deep_equal(current, head) or fs.fingerprint(repo.index) ~= index_id then
          if fs.same_file(journal.index_file, lock) then assert(uv.fs_unlink(lock)) end
          error('Git state changed while recovering an interrupted commit. Review ' .. journal_path(repo), 0)
        end
      end
      if not fs.same_file(journal.index_file, lock) then error('The index lock changed during commit recovery.', 0) end
      assert(uv.fs_rename(lock, repo.index))
    elseif index_id ~= journal.after then
      error('Git index changed after an interrupted commit. Review ' .. journal_path(repo), 0)
    end
  elseif head.ref ~= journal.ref or head.oid ~= journal.old or index_id ~= journal.before then
    error('Git state changed after an interrupted commit. Review ' .. journal_path(repo), 0)
  end
  discard(repo, journal)
  return head.oid == journal.new and journal.new or nil
end

local function hash_blob(repo, data)
  return git.line(git.run(repo, { 'hash-object', '-w', '--stdin' }, { stdin = data }))
end

local function text_mode(entry)
  return entry.mode == '100644' or entry.mode == '100755'
end

local function merge_index_entry(repo, directory, path, head, staged, selected)
  if git.same(head, staged) or git.same(staged, selected) then return selected end
  if git.same(head, selected) then return staged end
  local conflict = 'Selected changes overlap existing staging for ' .. vim.fn.strtrans(path) .. '. Review it in staging mode.'
  if not head or not staged or not selected or not text_mode(head) or not text_mode(staged) or not text_mode(selected) then
    error(conflict, 0)
  end
  local mode = staged.mode == head.mode and selected.mode or staged.mode
  local blobs = git.blobs(repo, { head, staged, selected }, nil, 2 * 1024 * 1024)
  local inputs = {}
  for index, entry in ipairs({ selected, head, staged }) do
    local data = blobs[entry.oid]
    if not data or data:find('\0', 1, true) then error(conflict, 0) end
    inputs[index] = fs.join(directory, 'merge-' .. index)
    assert(fs.write(inputs[index], data))
  end
  local output, result = git.run(repo, { 'merge-file', '-p', unpack(inputs) }, { allow_failure = true })
  if result.code ~= 0 then error(conflict, 0) end
  return { mode = mode, oid = hash_blob(repo, output) }
end

local function changes_commit(repo, directory, snap, selected, path_index)
  local updates = {}
  local scratch = { GIT_INDEX_FILE = fs.join(directory, 'commit-index') }
  git.run(repo, snap.head.oid and { 'read-tree', snap.head.oid } or { 'read-tree', '--empty' }, { env = scratch })
  for path, selection in pairs(selected) do
    local file = path_index[path]
    if selection.whole then
      if file.old_path then updates[file.old_path] = false end
      local entry = selection.entry
      if entry and entry.mode ~= '160000' then
        local _, result = git.run(repo, { 'cat-file', '-e', entry.oid }, { allow_failure = true })
        if result.code ~= 0 then
          local data = git.run(repo, { 'cat-file', 'blob', entry.oid }, { env = snap.env })
          assert(hash_blob(repo, data) == entry.oid, 'Git blob changed while preparing the commit')
        end
      end
      updates[path] = entry or false
    else
      updates[path] = { mode = selection.mode, oid = hash_blob(repo, selection.text) }
    end
  end
  git.update_index(repo, scratch, updates)
  local candidate = git.index_entries(repo, scratch)
  for path, entry in pairs(snap.base) do
    if updates[path] == nil and not git.same(entry, candidate[path]) then
      error('Selected changes would implicitly replace ' .. vim.fn.strtrans(path) .. '.', 0)
    end
  end
  return scratch, updates
end

local function prepare_index(repo, directory, snap, updates)
  local path = fs.join(directory, 'final-index')
  local env = { GIT_INDEX_FILE = path }
  local original = fs.read(repo.index)
  if original then
    assert(fs.write(path, original))
  else
    git.run(repo, { 'read-tree', '--empty' }, { env = env })
  end
  local entries = {}
  for name, entry in pairs(updates) do
    local staged = snap.staged[name]
    local merged = merge_index_entry(repo, directory, name, snap.base[name], staged, entry or nil)
    if not git.same(staged, merged) then entries[name] = merged or false end
  end
  git.update_index(repo, env, entries)
  local final = git.index_entries(repo, env)
  for name, entry in pairs(snap.staged) do
    if updates[name] == nil and not git.same(entry, final[name]) then
      error('Selected changes would overwrite staging for ' .. vim.fn.strtrans(name) .. '.', 0)
    end
  end
  assert(fs.write(path, assert(fs.read(path))))
  return path
end

local function config(repo, key)
  return git.line(git.run(repo, { 'config', '--get', key }, { allow_failure = true }))
end

local function hook(repo, name, env, args, stdin, allow_failure)
  local command = { 'hook', 'run', '--ignore-missing' }
  if stdin then command[#command + 1] = '--to-stdin=' .. stdin end
  command[#command + 1] = name
  if args then
    command[#command + 1] = '--'
    vim.list_extend(command, args)
  end
  local _, result = git.run(repo, command, { env = env, allow_failure = allow_failure })
  return result.code ~= 0 and git.error(result) or nil
end

local function author_env(repo, options, head, env)
  if options.author and options.author ~= '' then
    local name, email = options.author:match('^%s*(.-)%s*<([^<>]+)>%s*$')
    if not name or name == '' then error('Use Name <email> for the commit author.', 0) end
    env.GIT_AUTHOR_NAME, env.GIT_AUTHOR_EMAIL = name, email
  elseif options.amend then
    local author = git.records(git.line(git.run(repo, { 'show', '-s', '--format=%an%x00%ae%x00%aI', head })))
    env.GIT_AUTHOR_NAME, env.GIT_AUTHOR_EMAIL, env.GIT_AUTHOR_DATE = unpack(author)
  end
  git.run(repo, { 'var', 'GIT_AUTHOR_IDENT' }, { env = env })
  git.run(repo, { 'var', 'GIT_COMMITTER_IDENT' }, { env = env })
end

local function new_commit(repo, directory, head, env, tree, options)
  env.GIT_EDITOR = ':'
  author_env(repo, options, head, env)
  local file = fs.join(directory, 'COMMIT_EDITMSG')
  local message = options.message
  if options.signoff then
    local ident = git.line(git.run(repo, { 'var', 'GIT_COMMITTER_IDENT' }, { env = env }))
    local author = assert(ident:match('^(.- <[^>]+>) '), 'Invalid Git committer identity')
    message = git.run(repo, { 'interpret-trailers', '--if-exists=addIfDifferentNeighbor', '--trailer', 'Signed-off-by: ' .. author }, { stdin = message })
  end
  assert(fs.write(file, message))
  if options.hooks ~= false then hook(repo, 'pre-commit', env) end
  hook(repo, 'prepare-commit-msg', env, options.amend and { file, 'commit', head } or { file, 'message' })
  if options.hooks ~= false then hook(repo, 'commit-msg', env, { file }) end
  if git.line(git.run(repo, { 'write-tree' }, { env = env })) ~= tree then
    error('A Git hook changed the candidate tree. Review its edits before committing again.', 0)
  end
  message = assert(fs.read(file))
  local cleanup = config(repo, 'commit.cleanup')
  if cleanup ~= 'verbatim' then
    local args = { 'stripspace' }
    if cleanup == 'strip' then args[#args + 1] = '--strip-comments' end
    message = git.run(repo, args, { stdin = message })
  end
  if vim.trim(message) == '' then error('Enter a commit message.', 0) end
  local args = { 'commit-tree', tree }
  if options.amend then
    for parent in git.line(git.run(repo, { 'show', '-s', '--format=%P', head })):gmatch('%x+') do
      vim.list_extend(args, { '-p', parent })
    end
  elseif head then
    vim.list_extend(args, { '-p', head })
  end
  local sign = git.line(git.run(repo, { 'config', '--type=bool', '--get', 'commit.gpgsign' }, { allow_failure = true }))
  if options.sign == true or options.sign ~= false and sign == 'true' then args[#args + 1] = '-S' end
  vim.list_extend(args, { '-F', '-' })
  return git.line(git.run(repo, args, { env = env, stdin = message })), message
end

local function publish(repo, journal)
  local lock = repo.index .. '.lock'
  local installed, err = acquire_index_lock(repo, journal.index_file)
  if not installed then return false, err end
  local head = git.head(repo)
  if head.oid ~= journal.old or head.ref ~= journal.ref or fs.fingerprint(repo.index) ~= journal.before then
    return false, 'HEAD or the index changed. Refresh and review the selection before retrying.'
  end
  local args = { 'update-ref', '-m', journal.reflog }
  if journal.ref == 'HEAD' then args[#args + 1] = '--no-deref' end
  vim.list_extend(args, { journal.ref, journal.new, journal.old or repo.zero })
  local _, result = git.run(repo, args, { allow_failure = true })
  if result.code ~= 0 then return false, git.error(result) end
  local renamed, rename_error = uv.fs_rename(lock, repo.index)
  if not renamed then
    journal.pid = 0
    assert(fs.atomic(journal_path(repo), vim.mpack.encode(journal)))
    error('Commit ' .. journal.new .. ' was created. Index recovery is pending: ' .. tostring(rename_error), 0)
  end
  return true
end

-- Compare on-disk versions with the reviewed versions, never with a newer selection.
local function same_selected(file, current)
  return current and not current.problem and file.old_path == current.old_path
    and git.same(file.base, current.base) and git.same(file.work, current.work)
end

function M.changes(repo, reviewed, options)
  if vim.trim(options.message) == '' then error('Enter a commit message.', 0) end
  if git.operation(repo) then error('Complete the Git operation in staging mode before making a selective commit.', 0) end
  if options.amend and not reviewed.head.oid then error('There is no commit to amend.', 0) end
  M.recover(repo)
  local directory = fs.temp(repo.gitdir)
  local keep_directory = false
  local ok, result = pcall(function()
    local selected, predicate = {}, options.predicate or function(atom) return atom.checked end
    for _, file in ipairs(reviewed.files) do selected[file.path] = diff.selection(file, predicate) end
    if not next(selected) and not options.amend then error('Select changes to commit.', 0) end

    local capture_dir = fs.join(directory, 'capture')
    vim.fn.mkdir(capture_dir, 'p')
    local snap = snapshot.capture(repo, capture_dir)
    if next(snap.conflicts) then error('Resolve conflicts before committing.', 0) end
    if not vim.deep_equal(snap.head, reviewed.head) or snap.index_id ~= reviewed.index_id then
      error('HEAD or the index changed. Refresh and review the selection before retrying.', 0)
    end
    local by_path = {}
    for _, file in ipairs(snap.files) do by_path[file.path] = file end
    for _, file in ipairs(reviewed.files) do
      if selected[file.path] and not same_selected(file, by_path[file.path]) then
        error('The selected file changed since review: ' .. vim.fn.strtrans(file.path), 0)
      end
    end

    local env, updates = changes_commit(repo, directory, snap, selected, by_path)
    local tree = git.line(git.run(repo, { 'write-tree' }, { env = env }))
    if snap.head.oid and not options.amend and tree == git.line(git.run(repo, { 'rev-parse', snap.head.oid .. '^{tree}' })) then
      error('The selection produces an empty commit.', 0)
    end
    local oid, message = new_commit(repo, directory, snap.head.oid, env, tree, options)
    local checked = snapshot.read(repo)
    local checked_paths = {}
    for _, file in ipairs(checked.files) do checked_paths[file.path] = file end
    for path in pairs(selected) do
      if not same_selected(by_path[path], checked_paths[path]) then
        error('Selected files changed while the commit was prepared. Refresh and review the changes.', 0)
      end
    end

    local index_file = prepare_index(repo, directory, snap, updates)
    local journal = { pid = uv.os_getpid(), directory = directory, index_file = index_file, index = repo.index,
      new = oid, old = snap.head.oid, ref = snap.head.ref, before = snap.index_id, after = fs.fingerprint(index_file),
      reflog = (options.amend and 'commit (amend): ' or 'commit: ') .. (message:match('[^\r\n]+') or '') }
    assert(fs.write(journal_path(repo), vim.mpack.encode(journal), 'wx'))
    keep_directory = true
    local published, failure = publish(repo, journal)
    discard(repo, journal)
    keep_directory = false
    if not published then error(failure, 0) end

    local warnings = {}
    local post = hook(repo, 'post-commit', { GIT_INDEX_FILE = repo.index, GIT_EDITOR = ':' }, nil, nil, true)
    if post then warnings[#warnings + 1] = post end
    if options.amend then
      local rewrite = snap.head.oid .. ' ' .. oid .. '\n'
      git.run(repo, { 'notes', 'copy', '--for-rewrite=amend' }, { stdin = rewrite, allow_failure = true })
      local rewrite_file = fs.join(repo.gitdir, 'git-workbench-rewrite-' .. uv.hrtime())
      local written, write_error = fs.write(rewrite_file, rewrite, 'wx')
      local post_rewrite = written and hook(repo, 'post-rewrite', {}, { 'amend' }, rewrite_file, true) or write_error
      uv.fs_unlink(rewrite_file)
      if post_rewrite then warnings[#warnings + 1] = post_rewrite end
    end
    return { oid = oid, message = message, warnings = warnings }
  end)
  if not keep_directory then fs.remove(directory) end
  if not ok and keep_directory then
    local bytes = fs.read(journal_path(repo))
    if bytes then
      local journal = vim.mpack.decode(bytes)
      if journal.pid == uv.os_getpid() and journal.directory == directory then
        journal.pid = 0
        fs.atomic(journal_path(repo), vim.mpack.encode(journal))
      end
    end
  end
  if not ok then error(result, 0) end
  return result
end

function M.staged(repo, options)
  if options.reviewed and (options.reviewed.index_id ~= fs.fingerprint(repo.index)
    or not vim.deep_equal(options.reviewed.head, git.head(repo))) then
    error('HEAD or the index changed. Refresh and review the staged changes.', 0)
  end
  local args = { 'commit', '-F', '-' }
  if options.amend then args[#args + 1] = '--amend' end
  if options.signoff then args[#args + 1] = '--signoff' end
  if options.sign ~= nil then args[#args + 1] = options.sign and '--gpg-sign' or '--no-gpg-sign' end
  if options.hooks == false then args[#args + 1] = '--no-verify' end
  if options.author and options.author ~= '' then vim.list_extend(args, { '--author', options.author }) end
  git.run(repo, args, { stdin = options.message })
  return { oid = git.head(repo).oid, message = options.message, warnings = {} }
end

function M.stage(repo, paths, unstage)
  if #paths == 0 then return end
  local args = { 'add', '-A', '--pathspec-from-file=-', '--pathspec-file-nul' }
  if unstage then
    if git.head(repo).oid then
      args = { 'restore', '--staged', '--pathspec-from-file=-', '--pathspec-file-nul' }
    else
      args = { 'rm', '-r', '-f', '--cached', '--ignore-unmatch', '--pathspec-from-file=-', '--pathspec-file-nul' }
    end
  end
  git.run(repo, args, { stdin = table.concat(paths, '\0') .. '\0' })
end

function M.stage_fragment(repo, reviewed, file, selected, unstage)
  if fs.fingerprint(repo.index) ~= reviewed.index_id or not vim.deep_equal(git.head(repo), reviewed.head) then
    error('HEAD or the index changed. Refresh the staging diff.', 0)
  end
  if file.old_path or not file.hunks then error('Use the changed-file row to stage this entire file.', 0) end
  if not unstage then
    local snap = snapshot.read(repo)
    if not git.same(snap.work[file.path], file.work) then error('The worktree changed. Refresh the staging diff.', 0) end
  end
  local change = diff.selection(file, function(atom) return (selected[atom] == true) ~= unstage end)
  local dir = fs.temp(vim.fs.dirname(repo.index))
  local index_file, lock = fs.join(dir, 'index'), repo.index .. '.lock'
  local ok, err = pcall(function()
    local env = { GIT_INDEX_FILE = index_file }
    local existing = fs.read(repo.index)
    if existing then assert(fs.write(index_file, existing)) else git.run(repo, { 'read-tree', '--empty' }, { env = env }) end
    local entry = file.base
    if change then
      entry = change.entry
      if not change.whole then entry = { mode = change.mode, oid = hash_blob(repo, change.text) } end
      if change.whole and entry and not unstage then entry = { mode = entry.mode, oid = hash_blob(repo, file.new_text) } end
    end
    git.update_index(repo, env, { [file.path] = entry or false })
    local final = git.index_entries(repo, env)
    for path, staged in pairs(reviewed.staged) do
      if path ~= file.path and not git.same(staged, final[path]) then error('Staging would overwrite ' .. vim.fn.strtrans(path), 0) end
    end
    assert(acquire_index_lock(repo, index_file))
    if fs.fingerprint(repo.index) ~= reviewed.index_id or not vim.deep_equal(git.head(repo), reviewed.head) then
      error('HEAD or the index changed while staging. Refresh and retry.', 0)
    end
    assert(uv.fs_rename(lock, repo.index))
  end)
  if fs.same_file(index_file, lock) then uv.fs_unlink(lock) end
  fs.remove(dir)
  if not ok then error(err, 0) end
end

function M.patch(repo, reviewed, removing)
  local directory = fs.temp(repo.gitdir)
  local ok, result = pcall(function()
    local snap = snapshot.capture(repo, directory)
    if not vim.deep_equal(snap.head, reviewed.head) or snap.index_id ~= reviewed.index_id then
      error('HEAD or the index changed since review. Refresh before exporting changes.', 0)
    end
    local by_path, selected, remaining, full = {}, {}, {}, {}
    for _, file in ipairs(snap.files) do by_path[file.path] = file end
    local predicate = function(atom) return atom.checked end
    for _, file in ipairs(reviewed.files) do
      local chosen = diff.selection(file, predicate)
      if chosen then
        if not same_selected(file, by_path[file.path]) then error('Refresh the changes in ' .. vim.fn.strtrans(file.path), 0) end
        if removing and (file.untracked or not git.same(snap.base[file.path], snap.staged[file.path])
          or file.old_path and not git.same(snap.base[file.old_path], snap.staged[file.old_path])) then
          error('Shelving requires unstaged tracked changes. Review ' .. vim.fn.strtrans(file.path) .. ' or use Git stash.', 0)
        end
        selected[file.path] = chosen
        if removing then
          remaining[file.path] = diff.selection(file, function(atom) return not atom.checked end)
          full[file.path] = { whole = true, entry = file.work }
        end
      end
    end
    if not next(selected) then error('Select changes for the patch.', 0) end
    local function build(name, changes)
      local target = fs.join(directory, name)
      vim.fn.mkdir(target, 'p')
      local env = changes_commit(repo, target, snap, changes, by_path)
      return git.line(git.run(repo, { 'write-tree' }, { env = env }))
    end
    local head = snap.head.oid or build('empty', {})
    local function between(from, to)
      return git.run(repo, { 'diff', '--binary', '--full-index', '--no-ext-diff', '--no-textconv', from, to, '--' })
    end
    local patch = between(head, build('selected', selected))
    return { patch = patch, reverse = removing and between(build('remaining', remaining), build('full', full)) or nil }
  end)
  fs.remove(directory)
  if not ok then error(result, 0) end
  return result
end

return M
