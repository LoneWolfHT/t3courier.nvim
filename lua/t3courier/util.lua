local M = {}

function M.root(bufnr)
  bufnr = bufnr or 0
  local name = vim.api.nvim_buf_get_name(bufnr)
  local dir = name ~= '' and vim.fs.dirname(vim.fs.abspath(name)) or vim.fn.getcwd()
  return vim.fs.root(dir, '.git') or vim.fs.root(dir, '.hg')
end

function M.relpath(path, root)
  if not path or path == '' then return '' end
  path = vim.fs.abspath(path)
  root = root or M.root()
  if not root then return path end
  local ok, rel = pcall(vim.fs.relpath, root, path)
  if ok and rel and not rel:match '^%-%-' then return rel end
  return path
end

function M.abspath(path, root)
  if path:sub(1, 1) == '/' then return vim.fs.normalize(path) end
  return vim.fs.normalize(vim.fs.joinpath(root or M.root() or vim.fn.getcwd(), path))
end

function M.read_file(path)
  local f = vim.uv.fs_open(path, 'r', 438)
  if not f then return nil end
  local stat = vim.uv.fs_fstat(f)
  if not stat then vim.uv.fs_close(f) return nil end
  local data = vim.uv.fs_read(f, stat.size, 0)
  vim.uv.fs_close(f)
  return data
end

function M.write_file(path, data)
  local f = vim.uv.fs_open(path, 'w', 438)
  if not f then return false end
  local ok = vim.uv.fs_write(f, data, 0)
  vim.uv.fs_close(f)
  if ok == nil then return false end
  -- Keep an unmodified loaded buffer in sync so a later :w does not prompt
  -- about a file changed externally. Never clobber the user's edits.
  local bufnr = vim.fn.bufnr(path, false)
  if bufnr and bufnr > 0 and vim.api.nvim_buf_is_valid(bufnr)
      and vim.api.nvim_buf_is_loaded(bufnr) and not vim.bo[bufnr].modified then
    local lines = vim.split(data or '', '\n', { plain = true })
    if lines[#lines] == '' then lines[#lines] = nil end
    pcall(vim.api.nvim_buf_set_lines, bufnr, 0, -1, false, lines)
    vim.bo[bufnr].modified = false
  end
  return true
end

function M.sha256(data)
  return vim.fn.sha256(data)
end

function M.debounce(ms, fn)
  local timer = vim.uv.new_timer()
  return function(...)
    local args = { ... }
    timer:start(ms, 0, vim.schedule_wrap(function() fn(unpack(args)) end))
  end
end

function M.buf_lines(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then return {} end
  return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
end

function M.is_project_buffer(bufnr, root)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == '' or vim.bo[bufnr].buftype ~= '' then return false end
  root = root or M.root(bufnr)
  if not root then return false end
  local abs = vim.fs.abspath(name)
  return abs == root or abs:sub(1, #root + 1) == root .. '/'
end

function M.trim(t)
  return (t:gsub('^%s+', ''):gsub('%s+$', ''))
end

return M
