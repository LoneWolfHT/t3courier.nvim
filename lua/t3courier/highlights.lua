local Context = require('t3courier.context')

local M = {}

local ns = vim.api.nvim_create_namespace('t3courier_thread_refs')
local by_thread = {}

local function label(thread, status)
  local state = status == 'input' and 'needs input' or status == 'done' and 'done' or 'working'
  return (' │ T3 %s · %s'):format((thread and thread.title or 'thread'):sub(1, 40), state)
end

function M.setup()
  vim.api.nvim_set_hl(0, 'T3Reference', { default = true, link = 'Search' })
  vim.api.nvim_set_hl(0, 'T3ReferenceLabel', { default = true, link = 'Comment' })
end

function M.attach(id, refs, root)
  local marks = {}
  local thread = require('t3courier.state').thread(id, root)
  for _, ref in ipairs(refs or {}) do
    if ref.bufnr and vim.api.nvim_buf_is_valid(ref.bufnr) and ref.s then
      local ok, mark = pcall(vim.api.nvim_buf_set_extmark, ref.bufnr, ns, ref.s - 1, 0, {
        hl_group = 'T3Reference',
        hl_eol = true,
        end_row = (ref.e or ref.s) - 1,
        virt_lines = { { { label(thread, 'running'), 'T3ReferenceLabel' } } },
      })
      if ok then marks[#marks + 1] = { bufnr = ref.bufnr, id = mark, row = ref.s - 1, col = 0 } end
    end
  end
  by_thread[id] = marks
end

function M.update(id, status, root)
  local marks = by_thread[id]
  local thread = require('t3courier.state').thread(id, root)
  if status == 'done' or status == 'settled' then M.clear(id) return end
  if not marks then return end
  for _, mark in ipairs(marks) do
    if vim.api.nvim_buf_is_valid(mark.bufnr) then
      pcall(vim.api.nvim_buf_set_extmark, mark.bufnr, ns, mark.row, mark.col, {
        id = mark.id,
        virt_lines = { { { label(thread, status), 'T3ReferenceLabel' } } },
      })
    end
  end
end

function M.clear(id)
  local marks = by_thread[id]
  if not marks then return end
  for _, mark in ipairs(marks) do
    if vim.api.nvim_buf_is_valid(mark.bufnr) then
      pcall(vim.api.nvim_buf_del_extmark, mark.bufnr, ns, mark.id)
    end
  end
  by_thread[id] = nil
end

return M
