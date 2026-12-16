local M = {}

-- One place owns the credential file. No secrets in init.lua, .env, argv, or
-- the state file; the token is written once by the pairing flow and re-read at
-- setup(). Path follows Neovim's data dir (XDG_DATA_HOME on Linux).
function M.path()
  return vim.fs.joinpath(vim.fn.stdpath 'data', 't3courier', 'credentials.json')
end

function M.read()
  local f = vim.uv.fs_open(M.path(), 'r', 438)
  if not f then return nil end
  local stat = vim.uv.fs_fstat(f)
  if not stat then vim.uv.fs_close(f) return nil end
  local data = vim.uv.fs_read(f, stat.size, 0)
  vim.uv.fs_close(f)
  if not data then return nil end
  local ok, obj = pcall(vim.json.decode, data)
  if not ok or type(obj) ~= 'table' or type(obj.token) ~= 'string' or obj.token == '' then
    return nil
  end
  return obj
end

-- Write through a temp file in the same directory so a crash cannot leave a
-- partially written credential. The final file is owner-only (0600), and the
-- containing directory is private too (0700).
function M.write(obj)
  local path = M.path()
  local dir = vim.fs.dirname(path)
  vim.fn.mkdir(dir, 'p')
  pcall(vim.uv.fs_chmod, dir, 448) -- 0700

  local tmp = path .. '.tmp.' .. vim.fn.getpid()
  local f = vim.uv.fs_open(tmp, 'w', 384) -- 0600
  if not f then return false, 'Cannot open credentials file' end
  local written = vim.uv.fs_write(f, vim.json.encode(obj), 0)
  vim.uv.fs_close(f)
  if written == nil then
    pcall(vim.uv.fs_unlink, tmp)
    return false, 'Cannot write credentials file'
  end
  pcall(vim.uv.fs_chmod, tmp, 384)

  local ok, err = vim.uv.fs_rename(tmp, path)
  if not ok then
    -- Windows cannot rename over an existing file.
    pcall(vim.uv.fs_unlink, path)
    ok, err = vim.uv.fs_rename(tmp, path)
  end
  if not ok then
    pcall(vim.uv.fs_unlink, tmp)
    return false, err or 'Cannot rename credentials file'
  end
  return true
end

function M.delete()
  local ok, err = vim.uv.fs_unlink(M.path())
  if not ok and err ~= 'ENOENT' then return false, err end
  return true
end

-- Everything safe to show in :T3CourierStatus. Never includes the token.
function M.info(obj)
  obj = obj or M.read()
  if not obj then return nil end
  return {
    path = M.path(),
    url = obj.url,
    access = obj.access,
    issuedAt = obj.issuedAt,
    expiresAt = obj.expiresAt,
    scope = obj.scope,
  }
end

return M
