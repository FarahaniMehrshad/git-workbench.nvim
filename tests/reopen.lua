vim.opt.runtimepath:prepend(vim.fn.getcwd())
local git = require('git_workbench.git')
local snapshot = require('git_workbench.snapshot')
local state = require('git_workbench.state')
local done, failure

git.task(function()
  local repo = git.discover(arg[1])
  local data = state.open(repo, arg[2])
  local snap = snapshot.read(repo)
  state.attach(snap, data)
  for _, file in ipairs(snap.files) do
    if file.path == arg[3] then
      assert(#file.atoms == 2, 'Expected one remaining replacement')
      for _, atom in ipairs(file.atoms) do
        assert(atom.list == arg[4], 'Changelist membership was lost')
        assert(atom.checked == false, 'An excluded line became selected')
      end
      return
    end
  end
  error('Remaining file was lost')
end, function(ok, err)
  if not ok then failure = err end
  done = true
end)
assert(vim.wait(30000, function() return done end, 10), 'Restart test timed out')
assert(not failure, failure)
