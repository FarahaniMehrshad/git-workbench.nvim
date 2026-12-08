local M = {}

local function display(line)
  return vim.fn.strtrans(line)
end
M.display = display

function M.open(session, name, split, anchor)
  local view = session.views[name]
  if not view or not vim.api.nvim_buf_is_valid(view.buf) then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, ('git-workbench://%s/%s'):format(session.id, name))
    vim.bo[buf].buftype = 'nofile'
    vim.bo[buf].bufhidden = 'hide'
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = 'gitworkbench'
    vim.b[buf].git_workbench = session.id
    view = { buf = buf, rows = {} }
    session.views[name] = view
    M.map(view, 'n', '?', function() require('git_workbench').open('actions') end, 'Git Workbench actions')
  end
  if not view.win or not vim.api.nvim_win_is_valid(view.win) or vim.api.nvim_win_get_buf(view.win) ~= view.buf then
    anchor = anchor and vim.api.nvim_win_is_valid(anchor) and anchor or vim.api.nvim_get_current_win()
    view.win = vim.api.nvim_open_win(view.buf, true, { split = split, win = anchor })
    vim.wo[view.win].number = false
    vim.wo[view.win].relativenumber = false
    vim.wo[view.win].signcolumn = 'no'
    vim.wo[view.win].wrap = false
    vim.wo[view.win].foldcolumn = '0'
    vim.wo[view.win].cursorline = true
    vim.keymap.set('n', 'q', function()
      if vim.api.nvim_win_is_valid(view.win) then vim.api.nvim_win_close(view.win, false) end
    end, { buffer = view.buf, desc = 'Close Git Workbench view' })
  else
    vim.api.nvim_set_current_win(view.win)
  end
  return view
end

function M.rows(view, rows)
  local ns = vim.api.nvim_create_namespace('git-workbench')
  local cursor = view.win and vim.api.nvim_win_is_valid(view.win) and vim.api.nvim_win_get_cursor(view.win) or { 1, 0 }
  local old = view.rows[cursor[1]]
  local text, line = {}, math.min(cursor[1], #rows)
  for index, row in ipairs(rows) do
    text[index] = row.text
    if old and old.key and old.key == row.key then line = index end
  end
  vim.bo[view.buf].modifiable = true
  vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, text)
  vim.api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
  vim.bo[view.buf].modifiable = false
  for index, row in ipairs(rows) do
    if row.hl then vim.api.nvim_buf_set_extmark(view.buf, ns, index - 1, 0, { line_hl_group = row.hl }) end
  end
  view.rows = rows
  if line > 0 and view.win and vim.api.nvim_win_is_valid(view.win) then vim.api.nvim_win_set_cursor(view.win, { line, 0 }) end
end

function M.text(view, text, filetype)
  vim.bo[view.buf].filetype = filetype or 'gitworkbench'
  local rows = {}
  for _, line in ipairs(vim.split(text:gsub('\r\n', '\n'), '\n', { plain = true })) do
    rows[#rows + 1] = { text = line:gsub('%z', '^@') }
  end
  M.rows(view, rows)
end

function M.row(view)
  return view.rows[vim.api.nvim_win_get_cursor(0)[1]]
end

function M.selected(view, visual)
  local rows = {}
  local first, last = vim.api.nvim_win_get_cursor(0)[1], vim.api.nvim_win_get_cursor(0)[1]
  if visual then
    first = vim.fn.line('v')
    if first > last then first, last = last, first end
    vim.api.nvim_feedkeys(vim.keycode('<Esc>'), 'nx', false)
  end
  for index = first, last do
    if view.rows[index] then rows[#rows + 1] = view.rows[index] end
  end
  return rows
end

function M.map(view, modes, key, fn, desc)
  vim.keymap.set(modes, key, function()
    local ok, err = pcall(fn)
    if not ok then vim.notify(tostring(err), vim.log.levels.ERROR, { title = 'Git Workbench' }) end
  end, { buffer = view.buf, desc = desc })
end

function M.bind_multiple(view, key, fn, description)
  M.map(view, 'n', key, function() fn(M.selected(view, false)) end, description)
  M.map(view, 'x', key, function() fn(M.selected(view, true)) end, description)
end

function M.pick(items, title, callback, options)
  options = options or {}
  local origin = vim.api.nvim_get_current_win()
  local lines = vim.deepcopy(options.details or {})
  if #lines > 0 then lines[#lines + 1] = '' end
  for index, item in ipairs(items) do
    lines[#lines + 1] = options.numbered and ('%2d. %s'):format(index, item) or item
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local width = math.max(1, math.min(88, vim.o.columns - 4))
  local height = math.max(1, math.min(#lines, vim.o.lines - 6, 24))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor', style = 'minimal', border = 'rounded', title = title,
    width = width, height = height, row = math.floor((vim.o.lines - height - 2) / 2),
    col = math.floor((vim.o.columns - width - 2) / 2),
  })
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true

  local function close(index)
    vim.api.nvim_win_close(win, false)
    if not vim.api.nvim_win_is_valid(origin) then return end
    vim.api.nvim_set_current_win(origin)
    if index then callback(index) end
  end

  local picker = { buf = buf }
  for _, key in ipairs({ '<Esc>', 'q' }) do
    M.map(picker, 'n', key, function() close() end, 'Cancel')
  end
  if not options.numbered then
    vim.api.nvim_win_set_config(win, { footer = ' j/k or arrows to move    Enter to select    Esc to cancel ' })
    M.map(picker, 'n', '<CR>', function() close(vim.api.nvim_win_get_cursor(win)[1]) end, 'Select highlighted action')
    return
  end

  local number = ''
  local function update_footer(invalid)
    local text = invalid and 'Enter a listed number' or ('Number: %s   Enter: select   Esc: cancel'):format(number)
    vim.api.nvim_win_set_config(win, { footer = ' ' .. text .. ' ' })
  end

  for digit = 0, 9 do
    M.map(picker, 'n', tostring(digit), function()
      if #number >= #tostring(#items) then number = '' end
      number = number .. digit
      local index = tonumber(number)
      if not options.details and items[index] then vim.api.nvim_win_set_cursor(win, { index, 0 }) end
      update_footer()
    end, 'Enter action number')
  end
  M.map(picker, 'n', '<BS>', function()
    number = number:sub(1, -2)
    update_footer()
  end, 'Erase last digit')
  M.map(picker, 'n', '<CR>', function()
    local index = tonumber(number)
    if index and items[index] then close(index) else update_footer(true) end
  end, 'Select action')
  update_footer()
end

return M
