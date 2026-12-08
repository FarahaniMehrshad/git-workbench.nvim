local git = require('git_workbench.git')
local M = {}

local network = { GIT_TERMINAL_PROMPT = '0' }

function M.remotes(repo)
  return vim.split(vim.trim(git.run(repo, { 'remote' })), '\n', { trimempty = true })
end

local function setting(repo, key)
  return git.line(git.run(repo, { 'config', '--get', key }, { allow_failure = true }))
end

function M.target(repo, source)
  local head = source or git.head(repo).ref
  local branch = head:match('^refs/heads/(.+)$')
  local remote, target
  if branch then
    remote = setting(repo, 'branch.' .. branch .. '.pushRemote')
    if remote == '' then remote = setting(repo, 'remote.pushDefault') end
    if remote == '' then remote = setting(repo, 'branch.' .. branch .. '.remote') end
    target = setting(repo, 'branch.' .. branch .. '.merge'):match('^refs/heads/(.+)$') or branch
  end
  local remotes = M.remotes(repo)
  if not vim.tbl_contains(remotes, remote) then
    remote = vim.tbl_contains(remotes, 'origin') and 'origin' or remotes[1]
  end
  return { remote = remote, branch = target, source = head, tags = 'none' }
end

local function remote_oid(repo, url, ref)
  local output = git.run(repo, { 'ls-remote', '--refs', '--', url, ref }, { env = network })
  return output:match('^(%x+)\t')
end

local function ancestor(repo, a, b)
  local _, result = git.run(repo, { 'merge-base', '--is-ancestor', a, b }, { allow_failure = true })
  if result.code > 1 then error(git.error(result), 0) end
  return result.code == 0
end

function M.preview(repo, target)
  if not target.remote or not vim.tbl_contains(M.remotes(repo), target.remote) then
    error('Add a Git remote and select it as the push destination.', 0)
  end
  if not target.branch or target.branch == '' then error('Enter a destination branch.', 0) end
  local ref = 'refs/heads/' .. target.branch
  git.run(repo, { 'check-ref-format', ref })
  local urls = git.run(repo, { 'remote', 'get-url', '--push', '--all', '--', target.remote })
  local list = vim.split(git.line(urls), '\n', { trimempty = true })
  if #list ~= 1 then error('Select a remote with a single push URL for this preview.', 0) end
  local source = target.source or 'HEAD'
  local tip = git.line(git.run(repo, { 'rev-parse', '--verify', '--end-of-options', source .. '^{commit}' }))
  local oid = target.through or tip
  if target.through and not ancestor(repo, oid, tip) then error('The selected commit is no longer on the source branch.', 0) end
  local old = remote_oid(repo, list[1], ref)
  if old then
    local _, lookup = git.run(repo, { 'cat-file', '-e', old .. '^{commit}' }, { allow_failure = true })
    if lookup.code ~= 0 then
      git.run(repo, { 'fetch', '--no-tags', '--no-write-fetch-head', '--', list[1], ref }, { env = network })
      git.run(repo, { 'cat-file', '-e', old .. '^{commit}' })
    end
  end
  local records = git.records(git.run(repo, { 'log', '--reverse', '--topo-order', '-z', '--format=%H%x00%s%x00%an',
    old and (old .. '..' .. oid) or oid, '--' }))
  local commits = {}
  for index = 1, #records, 3 do
    commits[#commits + 1] = { oid = records[index], subject = records[index + 1], author = records[index + 2] }
  end
  return {
    target = vim.deepcopy(target), ref = ref, oid = oid, old = old, commits = commits,
    fast_forward = not old or ancestor(repo, old, oid), url = list[1],
  }
end

function M.command(...)
  local args = { 'push', '--no-follow-tags' }
  if M.hooks == false then args[#args + 1] = '--no-verify' end
  return vim.list_extend(args, { ... })
end

function M.send(repo, preview, options)
  options = options or {}
  local target = preview.target
  local url = git.line(git.run(repo, { 'remote', 'get-url', '--push', '--all', '--', target.remote }))
  if url ~= preview.url then error('The remote changed. Open a new push preview.', 0) end
  local args = M.command('--porcelain')
  if options.force then
    for _, pattern in ipairs(options.protected or { '^main$', '^master$' }) do
      if target.branch:match(pattern) then error('Force push is disabled for ' .. target.branch .. '.', 0) end
    end
    args[#args + 1] = '--force-with-lease=' .. preview.ref .. ':' .. (preview.old or '')
  elseif not preview.fast_forward then
    error('The destination has commits outside the selected history. Fetch and update before retrying.', 0)
  end
  if target.tags == 'all' then args[#args + 1] = '--tags' end
  if target.tags == 'follow' then args[#args + 1] = '--follow-tags' end
  vim.list_extend(args, { '--', target.remote, preview.oid .. ':' .. preview.ref })
  local output = git.run(repo, args, { env = network })
  if target.track then
    local branch = target.source:match('^refs/heads/(.+)$')
    if branch then
      local _, result = git.run(repo, { 'branch', '--set-upstream-to=' .. target.remote .. '/' .. target.branch, '--', branch }, { allow_failure = true })
      if result.code ~= 0 then return output, 'Push succeeded. Upstream setup failed: ' .. git.error(result) end
    end
  end
  return output
end

return M
