local fs = require('git_workbench.fs')
local git = require('git_workbench.git')
local M = {}

function M.lines(text)
  local lines, start = {}, 1
  while start <= #text do
    local finish = text:find('\n', start, true) or #text
    lines[#lines + 1] = text:sub(start, finish)
    start = finish + 1
  end
  return lines
end

function M.new_line(hunk, offset)
  local start, count = hunk[3], hunk[4]
  if count == 0 then return start + 1 end
  return start + math.min(offset or 0, count - 1)
end

function M.line_in_text(before, after, line)
  if before == after then return line end
  local compare = vim.text and vim.text.diff or vim.diff
  local offset = 0
  for _, hunk in ipairs(compare(before, after, {
    result_type = 'indices', algorithm = 'histogram', ignore_cr_at_eol = true,
  })) do
    local old_start, old_count, _, new_count = unpack(hunk)
    local first_old = old_count == 0 and old_start + 1 or old_start
    if line < first_old then break end
    if line < first_old + old_count then return M.new_line(hunk, line - first_old) end
    offset = offset + new_count - old_count
  end
  return line + offset
end

local function regular(entry)
  return not entry or entry.mode == '100644' or entry.mode == '100755'
end

function M.fragments(file)
  if file.problem then return end
  local old, new = file.base, file.work
  local a, b = file.old_text, file.new_text
  if file.old_path or not regular(old) or not regular(new) or a == nil or b == nil
    or a:find('\0', 1, true) or b:find('\0', 1, true) or a == b
    or old and new and old.mode ~= new.mode then
    file.atoms = { { side = 'file', text = '', hash = 'file', slot = 'file' } }
    return
  end

  file.old_lines, file.new_lines = M.lines(a), M.lines(b)
  local diff = vim.text and vim.text.diff or vim.diff
  file.hunks = diff(a, b, { result_type = 'indices', algorithm = 'histogram' })
  file.atoms = {}
  for _, hunk in ipairs(file.hunks) do
    local old_start, old_count, new_start, new_count = unpack(hunk)
    hunk.before = old_count == 0 and old_start or old_start - 1
    hunk.atoms = {}
    local anchor = fs.digest(table.concat(file.old_lines, '', hunk.before + 1, hunk.before + old_count)
      .. '\0' .. (file.old_lines[hunk.before] or '') .. '\0'
      .. (file.old_lines[hunk.before + old_count + 1] or ''))
    local function add(side, lines, offset, count)
      for i = 0, count - 1 do
        local atom = { side = side, text = lines[offset + i], line = offset + i, hunk = hunk }
        atom.hash = side .. fs.digest(atom.text)
        atom.slot = side .. anchor .. ':' .. i
        hunk.atoms[#hunk.atoms + 1] = atom
        file.atoms[#file.atoms + 1] = atom
      end
    end
    add('-', file.old_lines, old_start, old_count)
    add('+', file.new_lines, new_start, new_count)
  end
end

function M.selection(file, predicate)
  local selected = 0
  for _, atom in ipairs(file.atoms or {}) do
    if predicate(atom) then selected = selected + 1 end
  end
  if selected == 0 then return end
  if selected == #file.atoms then return { whole = true, entry = file.work } end

  local lines, cursor = {}, 1
  for _, hunk in ipairs(file.hunks) do
    for i = cursor, hunk.before do lines[#lines + 1] = file.old_lines[i] end
    for _, atom in ipairs(hunk.atoms) do
      if (atom.side == '+') == predicate(atom) then lines[#lines + 1] = atom.text end
    end
    cursor = hunk.before + hunk[2] + 1
  end
  for i = cursor, #file.old_lines do lines[#lines + 1] = file.old_lines[i] end
  return { text = table.concat(lines), mode = (file.work or file.base).mode }
end

function M.status(file)
  if file.problem == 'conflict' then return 'U' end
  if file.old_path then return 'R' end
  if file.untracked then return '?' end
  if not file.base then return 'A' end
  if not file.work then return 'D' end
  if git.same(file.base, file.work) then return file.status end
  return 'M'
end

return M
