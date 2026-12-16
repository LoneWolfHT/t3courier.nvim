local Composer = require('t3courier.composer')
local Util = require('t3courier.util')

local Source = {}

function Source.new(_, config)
  return setmetatable({ opts = config.opts or {} }, { __index = Source })
end

function Source:enabled()
  local state = Composer.state()
  return state ~= nil
    and vim.api.nvim_buf_is_valid(state.bufnr)
    and state.bufnr == vim.api.nvim_get_current_buf()
    and vim.api.nvim_get_mode().mode == 'i'
end

function Source:get_completions(ctx, resolve)
  local line = ctx.line or ''
  local line_index, col = ctx.cursor[1], ctx.cursor[2]
  local prefix = line:sub(1, col):match '@([^%s]*)$'
  if not prefix then
    resolve { items = {}, is_incomplete_forward = false, is_incomplete_backward = false }
    return
  end

  local range = {
    start = { line = line_index - 1, character = col - #prefix - 1 },
    ['end'] = { line = line_index - 1, character = col },
  }
  local items, seen = {}, {}
  local function add(word)
    if seen[word] then return end
    seen[word] = true
    items[#items + 1] = { label = word, textEdit = { range = range, newText = word } }
  end

  add '@buffer'
  add '@last'
  add '@lastline'
  local current = Composer.state()
  local root = current and current.root or Util.root()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if Util.is_project_buffer(buf, root) then
      add('@' .. Util.relpath(vim.api.nvim_buf_get_name(buf), root))
    end
  end

  resolve { items = items, is_incomplete_forward = false, is_incomplete_backward = false }
end

function Source.setup()
  local ok, cmp = pcall(require, 'blink.cmp')
  if not ok then return end
  pcall(cmp.add_source_provider, 't3courier', { module = 't3courier.blink', name = 'T3 refs' })
  pcall(cmp.add_filetype_source, 'markdown', 't3courier')
end

-- blink.cmp loads a provider via require(module).new(opts, config), so the
-- module itself must export the source class (with setup attached).
return Source
