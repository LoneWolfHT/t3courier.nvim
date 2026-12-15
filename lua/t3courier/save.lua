local Util = require('t3courier.util')
local Notify = require('t3courier.notify')

local M = {}

local function save_one(buf, root)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].modified then return nil end
  if not Util.is_project_buffer(buf, root) then return nil end
  if not vim.bo[buf].modifiable or vim.bo[buf].readonly then return nil end

  local name = vim.api.nvim_buf_get_name(buf)
  local ok, err = pcall(function()
    vim.api.nvim_buf_call(buf, function()
      if pcall(require, 'mini.trailspace') then require('mini.trailspace').trim() end
      vim.cmd 'silent update'
    end)
  end)
  if not ok then
    Notify.error('Save failed for ' .. Util.relpath(name, root) .. ': ' .. tostring(err))
    return nil
  end
  return name
end

function M.all(root)
  root = root or Util.root() or vim.fn.getcwd()
  local saved = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = save_one(buf, root)
    if name then saved[#saved + 1] = name end
  end
  return saved
end

function M.current()
  return save_one(vim.api.nvim_get_current_buf(), Util.root())
end

return M
