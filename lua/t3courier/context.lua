local Util = require('t3courier.util')

local M = {}

local function current_buf()
  return vim.api.nvim_get_current_buf()
end

function M.capture(bufnr, s, e, sc, ec)
  bufnr = bufnr or current_buf()
  if bufnr == 0 then bufnr = current_buf() end
  local name = vim.api.nvim_buf_get_name(bufnr)
  local root = Util.root(bufnr) or vim.fn.getcwd()
  local path = (name ~= '') and Util.relpath(name, root) or ''
  return { bufnr = bufnr, root = root, path = path, s = s, e = e, sc = sc, ec = ec }
end

function M.line_ref(bufnr, line)
  return M.capture(bufnr, line, line)
end

function M.token(ref)
  if not ref or not ref.path or ref.path == '' then return '' end
  if not ref.s then return '@' .. ref.path end
  if ref.e and ref.e ~= ref.s then return ('@%s:L%d-L%d'):format(ref.path, ref.s, ref.e) end
  if ref.sc and ref.ec and ref.ec > ref.sc then
    return ('@%s:L%d:C%d-C%d'):format(ref.path, ref.s, ref.sc, ref.ec)
  end
  return ('@%s:L%d'):format(ref.path, ref.s)
end

function M.render(ref)
  local token = M.token(ref)
  return token:sub(2)
end

local function source_path(source_buf, root)
  if not root or not source_buf or not vim.api.nvim_buf_is_valid(source_buf) then return '' end
  local name = vim.api.nvim_buf_get_name(source_buf)
  if name == '' then return '' end
  return Util.relpath(name, root)
end

-- Tokens refer to the other buffer in the composer split (`source_buf`),
-- never to the composer buffer or the current window.
function M.resolve(token, source_buf, root, source_win)
  if token == 'buffer' or token == 'last' or token == 'lastline' or token == 'this' or token == 'diagnostics' then
    local path = source_path(source_buf, root)
    if (token == 'lastline' or token == 'this') and path ~= '' then
      local line = source_win and vim.api.nvim_win_is_valid(source_win)
          and vim.api.nvim_win_get_cursor(source_win)[1] or nil
      if line then return ('%s:L%d'):format(path, line) end
    end
    return path
  end
  local path = token:gsub('^@', '')
  if path:match '^%./' then path = path:sub(3) end
  return path
end

function M.build_prompt(lines, source_buf, root, source_win)
  local out = {}
  for _, line in ipairs(lines) do
    local replaced = line:gsub('@(%S+)', function(token)
      return M.resolve(token, source_buf, root, source_win)
    end)
    out[#out + 1] = replaced
  end
  return table.concat(out, '\n')
end

return M
