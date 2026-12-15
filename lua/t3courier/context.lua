local Util = require('t3courier.util')

local M = {}

function M.capture(bufnr, s, e)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local root = Util.root(bufnr)
  local path = Util.relpath(vim.api.nvim_buf_get_name(bufnr), root)
  return { bufnr = bufnr, root = root, path = path, s = s, e = e }
end

function M.line_ref(bufnr, line)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  return M.capture(bufnr, line, line)
end

function M.token(ref)
  if not ref or not ref.path then return '' end
  if not ref.s then return '@' .. ref.path end
  if ref.e and ref.e ~= ref.s then return ('@%s:L%d-L%d'):format(ref.path, ref.s, ref.e) end
  return ('@%s:L%d'):format(ref.path, ref.s)
end

function M.render(ref)
  local token = M.token(ref)
  return token:sub(2)
end

function M.resolve(token, source_buf, root)
  root = root or Util.root(source_buf)
  if token == 'buffer' or token == 'this' or token == 'diagnostics' then
    local name = vim.api.nvim_buf_get_name(source_buf or 0)
    local path = name ~= '' and Util.relpath(name, root) or ''
    if token == 'this' then
      local line = vim.api.nvim_win_get_cursor(0)[1]
      return path ~= '' and ('%s:L%d'):format(path, line) or path
    end
    return path
  end
  local path = token:gsub('^@', '')
  if path:match '^%./' then path = path:sub(3) end
  return path
end

function M.build_prompt(lines, source_buf, root)
  local out = {}
  for _, line in ipairs(lines) do
    local replaced = line:gsub('@(%S+)', function(token) return M.resolve(token, source_buf, root) end)
    out[#out + 1] = replaced
  end
  return table.concat(out, '\n')
end

return M
