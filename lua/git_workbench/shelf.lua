local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local commit = require('git_workbench.commit')
local M = {}

local function directory(repo)
  local path = fs.join(repo.gitdir, 'git-workbench-shelves')
  vim.fn.mkdir(path, 'p', 448)
  return path
end

local function load(repo)
  local items = {}
  for name, kind in vim.fs.dir(directory(repo)) do
    if kind == 'directory' then
      local path = fs.join(directory(repo), name)
      local data = fs.read(fs.join(path, 'shelf.mpack'))
      if data then
        local info = vim.mpack.decode(data)
        items[#items + 1] = { name = info.name, date = info.date, path = path }
      end
    end
  end
  table.sort(items, function(a, b) return a.date > b.date end)
  return items
end

function M.apply(repo, patch, reverse)
  local args = { 'apply', '--whitespace=nowarn' }
  if reverse then args[#args + 1] = '--reverse' end
  local check = vim.list_extend(vim.deepcopy(args), { '--check', '-' })
  git.run(repo, check, { stdin = patch })
  args[#args + 1] = '-'
  git.run(repo, args, { stdin = patch })
end

function M.create(repo, snap, name)
  local payload = commit.patch(repo, snap, true)
  if payload.patch == '' or payload.reverse == '' then error('The selection has no changes to shelve.', 0) end
  local dir = fs.temp(directory(repo))
  assert(fs.write(fs.join(dir, 'changes.patch'), payload.patch, 'wx'))
  assert(fs.write(fs.join(dir, 'worktree.patch'), payload.reverse, 'wx'))
  assert(fs.atomic(fs.join(dir, 'shelf.mpack'), vim.mpack.encode({ name = name, date = os.time() })))
  local ok, err = pcall(M.apply, repo, payload.reverse, true)
  if not ok then error('Shelf patch saved. Could not remove the changes from the worktree: ' .. tostring(err), 0) end
  return dir
end

function M.register(actions, ctx)
  actions.shelve = function(session)
    ctx.input('Shelf name', nil, function(name)
      if vim.trim(name) == '' then error('Enter a shelf name.', 0) end
      ctx.confirm('Store the selected changes on a shelf and remove them from the worktree?', function()
        ctx.run(session, function() return M.create(session.repo, session.snap, name) end, function()
          vim.cmd.checktime()
          ctx.notice('Created shelf ' .. name)
          ctx.refresh(session)
        end)
      end)
    end)
  end
  actions.shelves = function(session)
    ctx.select(load(session.repo), 'Shelved changes', function(item) return item.name end, function(item)
      ctx.select({ 'Show diff', 'Apply and keep', 'Delete' }, item.name, nil, function(action)
        local patch = assert(fs.read(fs.join(item.path, 'changes.patch')))
        if action == 'Show diff' then
          ctx.content(session, 'shelf-diff', patch, 'diff')
        elseif action == 'Apply and keep' then
          ctx.run(session, function()
            local worktree_patch = fs.read(fs.join(item.path, 'worktree.patch'))
            if worktree_patch then
              local _, check = git.run(session.repo, { 'apply', '--check', '--whitespace=nowarn', '-' },
                { stdin = worktree_patch, allow_failure = true })
              if check.code == 0 then M.apply(session.repo, worktree_patch); return end
            end
            M.apply(session.repo, patch)
          end, function() vim.cmd.checktime(); ctx.refresh(session) end)
        else
          ctx.confirm('Delete shelf ' .. item.name .. '?', function() fs.remove(item.path) end)
        end
      end)
    end)
  end
  actions['export-patch'] = function(session)
    ctx.input('Write selected changes to patch file', nil, function(path)
      ctx.run(session, function()
        local payload = commit.patch(session.repo, session.snap)
        if payload.patch == '' then error('The selection has no changes to export.', 0) end
        assert(fs.write(vim.fn.expand(path), payload.patch, 'wx'))
      end, function() ctx.notice('Wrote ' .. path) end)
    end)
  end
  actions['apply-patch'] = function(session)
    ctx.input('Patch file', nil, function(path)
      local patch = assert(fs.read(vim.fn.expand(path)))
      ctx.content(session, 'patch-preview', patch, 'diff')
      ctx.confirm('Apply ' .. path .. ' to the worktree?', function()
        ctx.run(session, function() M.apply(session.repo, patch) end, function() vim.cmd.checktime(); ctx.refresh(session) end)
      end)
    end)
  end
end

return M
