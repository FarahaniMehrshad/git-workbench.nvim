vim.opt.runtimepath:prepend(vim.fn.getcwd())
local commit = require('git_workbench.commit')
local diff = require('git_workbench.diff')
local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local push = require('git_workbench.push')
local review = require('git_workbench.review')
local shelf = require('git_workbench.shelf')
local snapshot = require('git_workbench.snapshot')
local state = require('git_workbench.state')
local dir = fs.temp(vim.fn.fnamemodify(vim.fn.tempname(), ':h'))
local finished, failure

local function eq(actual, expected)
  if not vim.deep_equal(actual, expected) then
    error(vim.inspect({ actual = actual, expected = expected }), 2)
  end
end

local function put(repo, path, value)
  assert(fs.write(fs.join(repo.root, path), value))
end

local function checked(snap, path, text)
  for _, file in ipairs(snap.files) do
    if file.path == path then
      for _, atom in ipairs(file.atoms) do atom.checked = not text or atom.text:find(text, 1, true) ~= nil end
      return file
    end
  end
  error('Missing file ' .. path)
end

git.task(function()
  local root = { root = fs.join(dir, 'work') }
  vim.fn.mkdir(root.root, 'p')
  git.run(root, { 'init', '-b', 'main' })
  local repo = git.discover(root.root)
  git.run(repo, { 'config', 'user.name', 'Git Workbench Test' })
  git.run(repo, { 'config', 'user.email', 'workbench@example.invalid' })
  git.run(repo, { 'config', 'core.autocrlf', 'false' })

  put(repo, 'notes.txt', 'one\ntwo\nthree\nfour\nfive\n')
  local snap = snapshot.read(repo)
  checked(snap, 'notes.txt')
  local initial = commit.changes(repo, snap, { message = 'initial' }).oid
  eq(git.run(repo, { 'status', '--porcelain' }), '')

  put(repo, 'notes.txt', 'one\nstaged\nthree\nfour\nfive\n')
  commit.stage(repo, { 'notes.txt' })
  put(repo, 'notes.txt', 'one\nstaged\nthree\nfour\nselected\n')
  put(repo, 'with spaces.txt', 'unrelated\n')
  commit.stage(repo, { 'with spaces.txt' })
  local loaded = state.open(repo, fs.join(dir, 'state'))
  local concurrent_repo = vim.tbl_extend('force', {}, repo)
  local stale = state.load(concurrent_repo)
  local later = state.create(loaded, 'Later', 'Do this separately')
  snap = snapshot.read(repo)
  state.attach(snap, loaded)
  local file = checked(snap, 'notes.txt')
  for _, atom in ipairs(file.atoms) do
    atom.checked = atom.text == 'five\n' or atom.text == 'selected\n'
    if not atom.checked then atom.list = later.id end
  end
  state.collect(snap, loaded)
  state.save(repo, loaded)
  stale.mode = 'staging'
  local saved, save_error = pcall(state.save, concurrent_repo, stale, true)
  assert(not saved and save_error:find('another Neovim session', 1, true), tostring(save_error))
  local reopened = state.load(repo)
  snap = snapshot.read(repo)
  state.attach(snap, reopened)
  local second = commit.changes(repo, snap, { message = 'only the last line' }).oid
  eq(git.run(repo, { 'show', 'HEAD:notes.txt' }), 'one\ntwo\nthree\nfour\nselected\n')
  eq(git.run(repo, { 'show', ':notes.txt' }), 'one\nstaged\nthree\nfour\nselected\n')
  eq(git.run(repo, { 'show', ':with spaces.txt' }), 'unrelated\n')
  eq(fs.read(fs.join(repo.root, 'notes.txt')), 'one\nstaged\nthree\nfour\nselected\n')
  state.collect(snap, reopened, function(atom) return atom.checked end)
  state.save(repo, reopened)
  local restart = git.process({ vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', 'tests/reopen.lua',
    repo.root, fs.join(dir, 'state'), 'notes.txt', later.id }, { cwd = vim.fn.getcwd() })
  assert(restart.code == 0, git.error(restart))
  snap = snapshot.read(repo)
  state.attach(snap, state.load(repo))
  for _, candidate in ipairs(snap.files) do
    if candidate.path == 'notes.txt' then
      eq(#candidate.atoms, 2)
      for _, atom in ipairs(candidate.atoms) do
        eq(atom.list, later.id)
        eq(atom.checked, false)
      end
    end
  end

  put(repo, 'zero.bin', '\0a\255b\r\n')
  snap = snapshot.read(repo)
  checked(snap, 'zero.bin')
  local third = commit.changes(repo, snap, { message = 'binary', signoff = true }).oid
  eq(git.run(repo, { 'show', 'HEAD:zero.bin' }), '\0a\255b\r\n')
  assert(git.run(repo, { 'show', '-s', '--format=%B' }):find('Signed-off-by: Git Workbench Test', 1, true))

  local remote = fs.join(dir, 'remote.git')
  git.run(repo, { 'init', '--bare', remote })
  git.run(repo, { 'remote', 'add', 'origin', remote })
  local target = push.target(repo)
  target.through, target.track = second, true
  local preview = push.preview(repo, target)
  eq(vim.tbl_map(function(item) return item.oid end, preview.commits), { initial, second })
  local _, warning = push.send(repo, preview)
  eq(warning, nil)
  eq(git.line(git.run({ root = remote }, { 'rev-parse', 'refs/heads/main' })), second)
  eq(git.head(repo).oid, third)
  eq(git.line(git.run(repo, { 'rev-parse', '@{upstream}' })), second)

  local old_preview = push.preview(repo, push.target(repo))
  local upstream = fs.join(dir, 'upstream')
  git.run(repo, { 'clone', '--branch', 'main', '--', remote, upstream })
  local upstream_repo = git.discover(upstream)
  git.run(upstream_repo, { 'config', 'user.name', 'Upstream' })
  git.run(upstream_repo, { 'config', 'user.email', 'upstream@example.invalid' })
  git.run(upstream_repo, { 'commit', '--allow-empty', '-m', 'remote advanced' })
  git.run(upstream_repo, { 'push' })
  assert(not pcall(push.send, repo, old_preview), 'A stale push preview overwrote upstream history')
  eq(git.head(repo).oid, third)
  eq(push.preview(repo, push.target(repo)).fast_forward, false)

  local hook = fs.join(repo.gitdir, 'hooks', 'pre-commit')
  assert(fs.write(hook, '#!/bin/sh\necho workbench-test-hook >&2\nexit 1\n'))
  assert(vim.uv.fs_chmod(hook, 493))
  put(repo, 'reject.txt', 'rejected\n')
  snap = snapshot.read(repo)
  checked(snap, 'reject.txt')
  local before = fs.fingerprint(repo.index)
  local ok, err = pcall(commit.changes, repo, snap, { message = 'must fail' })
  assert(not ok and tostring(err):find('workbench-test-hook', 1, true), tostring(err))
  eq(fs.fingerprint(repo.index), before)
  eq(git.head(repo).oid, third)
  assert(vim.uv.fs_unlink(hook))

  git.run(repo, { 'config', 'core.autocrlf', 'true' })
  put(repo, 'rename me.txt', 'first\r\nsecond\r\n')
  snap = snapshot.read(repo)
  checked(snap, 'rename me.txt')
  local fourth = commit.changes(repo, snap, { message = 'normalize CRLF' }).oid
  eq(git.run(repo, { 'show', 'HEAD:rename me.txt' }), 'first\nsecond\n')
  assert(vim.uv.fs_rename(fs.join(repo.root, 'rename me.txt'), fs.join(repo.root, 'renamed file.txt')))
  snap = snapshot.read(repo)
  eq(checked(snap, 'renamed file.txt').old_path, 'rename me.txt')
  local amended = commit.changes(repo, snap, { message = 'amend with rename', amend = true }).oid
  assert(amended ~= fourth)
  eq(git.line(git.run(repo, { 'rev-parse', 'HEAD^' })), third)
  eq(git.run(repo, { 'show', 'HEAD:renamed file.txt' }), 'first\nsecond\n')

  local linked = fs.join(dir, 'linked')
  git.run(repo, { '-c', 'core.autocrlf=false', 'worktree', 'add', '-b', 'linked', '--', linked })
  local worktree = git.discover(linked)
  assert(repo.index ~= worktree.index)
  git.run(worktree, { 'config', 'core.autocrlf', 'false' })
  put(worktree, 'renamed file.txt', 'stage this\nkeep this\n')
  snap = snapshot.read(worktree)
  local fragmented = checked(snap, 'renamed file.txt')
  commit.stage_fragment(worktree, snap, fragmented, { [fragmented.atoms[1]] = true, [fragmented.atoms[3]] = true }, false)
  eq(git.run(worktree, { 'show', ':renamed file.txt' }), 'second\nstage this\n')
  commit.stage(worktree, { 'renamed file.txt' }, true)
  snap = snapshot.read(worktree)
  fragmented = checked(snap, 'renamed file.txt')
  local intended = diff.selection(fragmented, function(atom) return atom ~= fragmented.atoms[1] end).text
  for index, atom in ipairs(fragmented.atoms) do atom.checked = index == 1 end
  local stored = shelf.create(worktree, snap, 'Partial shelf')
  eq(fs.read(fs.join(worktree.root, fragmented.path)), intended)
  shelf.apply(worktree, assert(fs.read(fs.join(stored, 'worktree.patch'))))
  eq(fs.read(fs.join(worktree.root, fragmented.path)), 'stage this\nkeep this\n')

  local transaction = fs.temp(worktree.gitdir)
  local candidate = fs.join(transaction, 'final-index')
  assert(fs.write(candidate, assert(fs.read(worktree.index))))
  git.run(worktree, { 'add', '--', 'renamed file.txt' }, { env = { GIT_INDEX_FILE = candidate } })
  local tree = git.line(git.run(worktree, { 'write-tree' }, { env = { GIT_INDEX_FILE = candidate } }))
  local interrupted_oid = git.line(git.run(worktree, { 'commit-tree', tree, '-p', amended, '-m', 'interrupted' }))
  local journal = { index = worktree.index, directory = transaction, index_file = candidate, pid = 0,
    old = amended, new = interrupted_oid, ref = 'refs/heads/linked', before = fs.fingerprint(worktree.index), after = fs.fingerprint(candidate) }
  assert(fs.atomic(fs.join(worktree.gitdir, 'git-workbench-transaction'), vim.mpack.encode(journal)))
  assert(vim.uv.fs_link(candidate, worktree.index .. '.lock'))
  git.run(worktree, { 'update-ref', journal.ref, journal.new, journal.old })
  eq(commit.recover(worktree), interrupted_oid)
  eq(git.run(worktree, { 'status', '--porcelain' }), '')
  eq(git.head(repo).oid, amended)

  local parsed = review.remote('git@gitlab.example:group/sub/project.git', 'origin', { ['gitlab.example'] = 'gitlab' })
  eq(parsed.prefix, 'projects/group%2Fsub%2Fproject')
  local args, body = review.request(parsed, parsed.prefix .. '/merge_requests/12/discussions', 'POST', {
    body = 'comment', position = { new_line = 3, old_path = 'space path.lua', new_path = 'space path.lua' },
  })
  eq(args, { 'glab', 'api', '--hostname', 'gitlab.example', '-X', 'POST', '--input', '-',
    'projects/group%2Fsub%2Fproject/merge_requests/12/discussions' })
  eq(vim.json.decode(body).position.new_path, 'space path.lua')
  local gh = review.remote('https://github.com/acme/project.git', 'origin')
  eq(review.request(gh, gh.prefix .. '/pulls'), { 'gh', 'api', '--hostname', 'github.com', '-X', 'GET', 'repos/acme/project/pulls' })
  local rows = review.diff_rows('@@ -2,2 +3,2 @@\n context\n-old\n+new')
  eq(rows[2].old_line, 2)
  eq(rows[2].new_line, 3)
  eq(rows[3].side, 'LEFT')
  eq(rows[4].number, 4)
end, function(ok, err)
  if not ok then failure = err end
  finished = true
end)

local completed = vim.wait(120000, function() return finished end, 10)
fs.remove(dir)
assert(completed, 'Integration suite timed out')
assert(not failure, failure)
print('Git Workbench integration tests passed')
