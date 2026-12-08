local source = debug.getinfo(1, 'S').source
assert(source:sub(1, 1) == '@', 'Run this installer with dofile() in Neovim.')
local root = vim.fs.dirname(vim.fs.abspath(source:sub(2)))
local uv = vim.uv
assert(uv.fs_stat(vim.fs.joinpath(root, 'plugin', 'git-workbench.lua')), 'Git Workbench was not found beside this installer.')

local plugins = vim.fs.joinpath(vim.fn.stdpath('config'), 'lua', 'mehrshad', 'plugins')
local directory = uv.fs_stat(plugins)
assert(directory and directory.type == 'directory', 'The expected lazy.nvim plugin directory was not found: ' .. plugins)

local destination = vim.fs.joinpath(plugins, 'git-workbench.lua')
local spec = ([=[return {
  dir = %q,
  cmd = "GitWorkbench",
  main = "git_workbench",
  opts = { gutter = false },
}
]=]):format(vim.fs.normalize(root))

local fd, err, code = uv.fs_open(destination, 'wx', 420)
if not fd and code == 'EEXIST' then
  local current = assert(io.open(destination, 'rb'))
  local contents = current:read('*a')
  current:close()
  assert(contents == spec, 'A different Git Workbench configuration is already present: ' .. destination)
  print('Git Workbench is already installed. Restart Neovim to use :GitWorkbench.')
  return
end
assert(fd, err)

local bytes, write_error = uv.fs_write(fd, spec, 0)
local synced, sync_error = uv.fs_fsync(fd)
uv.fs_close(fd)
if bytes ~= #spec or not synced then
  uv.fs_unlink(destination)
  error(write_error or sync_error or 'Could not write the complete plugin specification.', 0)
end
print('Git Workbench installed. Restart Neovim and run :GitWorkbench in a Git repository.')
