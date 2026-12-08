if vim.g.loaded_git_workbench then return end
if vim.fn.has('nvim-0.11') == 0 then
  vim.notify('Git Workbench requires Neovim 0.11 or newer', vim.log.levels.ERROR)
  return
end
vim.g.loaded_git_workbench = true
require('git_workbench').install()
