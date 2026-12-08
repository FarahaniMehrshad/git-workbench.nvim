local diff = require('git_workbench.diff')
local state = require('git_workbench.state')
local view = require('git_workbench.view')
local M = {}

local function checkbox(atoms)
  local selected = 0
  for _, atom in ipairs(atoms) do
    if atom.checked then selected = selected + 1 end
  end
  if selected == 0 then return '[ ]' end
  if selected == #atoms then return '[x]' end
  return '[-]'
end
M.checkbox = checkbox

local function label(file)
  local path = view.display(file.path)
  return file.old_path and (view.display(file.old_path) .. ' → ' .. path) or path
end

local function group_rows(session, rows, group, dirty_paths)
  local collapsed = session.collapsed[group.id]
  local marker = collapsed and '▸' or '▾'
  local suffix = group.active and ' •' or ''
  local box = group.atoms and checkbox(group.atoms) .. ' ' or ''
  rows[#rows + 1] = { key = group.id, kind = 'group', group = group.id, atoms = group.atoms, files = group.files,
    text = ('%s %s%s%s'):format(marker, box, view.display(group.name), suffix), hl = group.active and 'Title' or 'Directory' }
  if collapsed then return end
  for _, file in ipairs(group.files) do
    local atoms = group.members and group.members[file]
    local token = atoms and checkbox(atoms) .. ' ' or ''
    local dirty = dirty_paths[file.path] and '  [+]' or ''
    rows[#rows + 1] = { key = group.id .. '\0' .. file.path, kind = 'file', group = group.id, file = file, atoms = atoms,
      text = ('  %s%s %s%s'):format(token, diff.status(file), label(file), dirty), hl = file.problem == 'conflict' and 'DiagnosticError' or nil }
  end
end

local function changelists(session, rows, dirty_paths)
  local data, groups = session.data, {}
  for _, list in ipairs(data.lists) do
    groups[list.id] = { id = list.id, name = list.name, active = list.id == data.active, files = {}, atoms = {}, members = {} }
  end
  groups.unversioned = { id = 'unversioned', name = 'Unversioned Files', files = {}, atoms = {}, members = {} }
  groups.conflict = { id = 'conflict', name = 'Conflicts', files = {} }
  groups.ignored = { id = 'ignored', name = 'Ignored', files = {} }
  groups['index-only'] = { id = 'index-only', name = 'Index and submodule changes', files = {} }
  for _, file in ipairs(session.snap.files) do
    if file.problem then
      local group = groups[file.problem]
      group.files[#group.files + 1] = file
    else
      for _, atom in ipairs(file.atoms) do
        local group = groups[atom.list] or groups[data.active]
        if not group.members[file] then
          group.members[file] = {}
          group.files[#group.files + 1] = file
        end
        table.insert(group.members[file], atom)
        table.insert(group.atoms, atom)
      end
    end
  end
  for _, list in ipairs(data.lists) do group_rows(session, rows, groups[list.id], dirty_paths) end
  for _, id in ipairs({ 'unversioned', 'conflict', 'index-only', 'ignored' }) do
    if #groups[id].files > 0 then group_rows(session, rows, groups[id], dirty_paths) end
  end
end

local function staging(session, rows, dirty_paths)
  local groups = {
    { id = 'staged', name = 'Staged', files = {} }, { id = 'unstaged', name = 'Unstaged', files = {} },
    { id = 'unversioned', name = 'Unversioned Files', files = {} }, { id = 'conflicts', name = 'Conflicts', files = {} },
    { id = 'ignored', name = 'Ignored', files = {} },
  }
  for _, file in ipairs(session.snap.files) do
    if file.problem == 'conflict' then
      table.insert(groups[4].files, file)
    elseif file.problem == 'ignored' then
      table.insert(groups[5].files, file)
    elseif file.untracked then
      table.insert(groups[3].files, file)
    else
      if file.status:sub(1, 1) ~= '.' then table.insert(groups[1].files, file) end
      if file.status:sub(2, 2) ~= '.' then table.insert(groups[2].files, file) end
    end
  end
  for _, group in ipairs(groups) do
    if #group.files > 0 or group.id == 'staged' or group.id == 'unstaged' then group_rows(session, rows, group, dirty_paths) end
  end
end

function M.render(session)
  local panel = session.views.changes
  if not panel or not vim.api.nvim_buf_is_valid(panel.buf) then return end
  local rows = { { text = '? Actions', hl = 'Comment' } }
  if session.snap then
    local ref = session.snap.head.ref:gsub('^refs/heads/', '')
    if ref == 'HEAD' then ref = (session.snap.head.oid or 'HEAD'):sub(1, 10) .. ' (detached)' end
    rows[1] = { text = view.display(ref) .. '  ·  ? Actions', hl = 'Title' }
    local dirty_paths = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.bo[buf].modified and vim.bo[buf].buftype == '' then
        local name = vim.api.nvim_buf_get_name(buf)
        local path = name ~= '' and vim.fs.relpath(session.repo.root, name)
        if path then dirty_paths[path] = true end
      end
    end
    if session.data.mode == 'staging' then
      staging(session, rows, dirty_paths)
    else
      changelists(session, rows, dirty_paths)
    end
    if #session.snap.files == 0 then rows[#rows + 1] = { text = 'Working tree clean', hl = 'Comment' } end
  else
    rows[#rows + 1] = { text = 'Reading Git status…', hl = 'Comment' }
  end
  view.rows(panel, rows)
end

function M.diff_rows(file, list)
  local rows = { { text = label(file) .. '  ·  o Open source', hl = 'Title' } }
  if not file.hunks then
    if file.atoms then
      rows[#rows + 1] = { text = checkbox(file.atoms) .. ' Entire file', file = file, atoms = file.atoms, kind = 'hunk' }
    end
    if file.old_text and file.new_text and not file.old_text:find('\0', 1, true) and not file.new_text:find('\0', 1, true) then
      local unified = (vim.text and vim.text.diff or vim.diff)(file.old_text, file.new_text, { ctxlen = 3 })
      local line
      for _, text in ipairs(vim.split(unified, '\n', { trimempty = true })) do
        local side = text:sub(1, 1)
        local start, count = text:match('^@@ %-%d+,?%d* %+(%d+),?(%d*) @@')
        if start then line = tonumber(start) + (count == '0' and 1 or 0) end
        rows[#rows + 1] = { text = view.display(text), line = line,
          hl = side == '+' and 'DiffAdd' or side == '-' and 'DiffDelete' or nil }
        if line and (side == '+' or side == ' ') then line = line + 1 end
      end
    else
      rows[#rows + 1] = { text = 'Binary, large, or special file', hl = 'Comment' }
    end
    return rows
  end
  for index, hunk in ipairs(file.hunks) do
    local atoms = hunk.atoms
    local available = list and vim.tbl_filter(function(atom) return atom.list == list end, atoms) or atoms
    if #available > 0 then
      local previous, following = file.hunks[index - 1], file.hunks[index + 1]
      local old_before, old_count, new_count = hunk.before, hunk[2], hunk[4]
      local new_start = diff.new_line(hunk)
      local first_old = previous and previous.before + previous[2] + 1 or 1
      local last_old = following and following.before or #file.old_lines
      rows[#rows + 1] = { key = tostring(index), kind = 'hunk', file = file, atoms = available, hl = 'DiffChange',
        line = new_start,
        text = ('%s @@ -%d,%d +%d,%d @@'):format(checkbox(available), unpack(hunk, 1, 4)) }
      for old = math.max(first_old, old_before - 2), old_before do
        rows[#rows + 1] = { text = '    ' .. view.display(file.old_lines[old]:gsub('\n$', '')),
          line = new_start - 1 - (old_before - old) }
      end
      for i, atom in ipairs(atoms) do
        local enabled = not list or atom.list == list
        rows[#rows + 1] = { key = index .. ':' .. i, kind = 'line', file = file,
          atoms = enabled and { atom } or nil,
          line = atom.side == '+' and atom.line or diff.new_line(hunk, atom.line - hunk[1]),
          text = (enabled and checkbox({ atom }) or '   ') .. ' ' .. atom.side .. view.display(atom.text:gsub('\n$', '')),
          hl = atom.side == '+' and 'DiffAdd' or 'DiffDelete' }
      end
      local old_end = old_before + old_count
      for old = old_end + 1, math.min(last_old, old_end + 3) do
        rows[#rows + 1] = { text = '    ' .. view.display(file.old_lines[old]:gsub('\n$', '')),
          line = new_start + new_count + old - old_end - 1 }
      end
    end
  end
  return rows
end

return M
