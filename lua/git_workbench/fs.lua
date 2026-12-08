local uv = vim.uv
local M = {}

function M.join(...)
  return vim.fs.joinpath(...)
end

function M.read(path)
  local fd, err, code = uv.fs_open(path, 'r', 0)
  if not fd then return nil, err, code end
  local stat = uv.fs_fstat(fd)
  local data, read_error = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  return data, read_error
end

function M.write(path, data, flags)
  local fd, err = uv.fs_open(path, flags or 'w', 384)
  if not fd then return nil, err end
  local offset = 0
  while offset < #data do
    local count, write_error = uv.fs_write(fd, data:sub(offset + 1), offset)
    if not count or count == 0 then
      uv.fs_close(fd)
      return nil, write_error or 'incomplete write'
    end
    offset = offset + count
  end
  local ok, sync_error = uv.fs_fsync(fd)
  uv.fs_close(fd)
  return ok, sync_error
end

function M.atomic(path, data)
  local source = path .. '.tmp-' .. uv.os_getpid() .. '-' .. uv.hrtime()
  local ok, err = M.write(source, data, 'wx')
  if ok then ok, err = uv.fs_rename(source, path) end
  if not ok then uv.fs_unlink(source) end
  return ok, err
end

function M.digest(bytes)
  return vim.fn.sha256(vim.base64.encode(bytes))
end

function M.fingerprint(path)
  local bytes, err, code = M.read(path)
  if bytes then return M.digest(bytes) end
  if code == 'ENOENT' then return '-' end
  error(err, 0)
end

function M.temp(parent)
  return assert(uv.fs_mkdtemp(M.join(parent, 'git-workbench-XXXXXX')))
end

function M.remove(dir)
  vim.fs.rm(dir, { recursive = true, force = true })
end

function M.exists(path)
  return uv.fs_stat(path) ~= nil
end

function M.same_file(a, b)
  local first, second = uv.fs_stat(a), uv.fs_stat(b)
  return first and second and first.dev == second.dev and first.ino ~= 0 and first.ino == second.ino
end

function M.alive(pid)
  if type(pid) ~= 'number' or pid < 1 then return false end
  local result, _, code = uv.kill(pid, 0)
  return result ~= nil or code == 'EPERM'
end

return M
