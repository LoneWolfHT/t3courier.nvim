local MCP = require('t3courier.mcp')
local Notify = require('t3courier.notify')
local Composer = require('t3courier.composer')
local Context = require('t3courier.context')
local Threads = require('t3courier.threads')

local M = {}
local ready = false

local function optional(name)
  local ok, mod = pcall(require, name)
  return ok and mod or nil
end

local function map(mode, lhs, fn, desc)
  vim.keymap.set(mode, lhs, fn, { desc = '[T3] ' .. desc, silent = true })
end

function M.setup(opts)
  if ready and not opts then return true end
  MCP.setup(opts or {})
  if not MCP.configured() then
    Notify.error('T3 MCP credentials missing: set T3_MCP_URL and T3_MCP_TOKEN in your config/.env or init.lua, or disable this plugin in your config')
    return false
  end

  local Highlights = optional('t3courier.highlights')
  if Highlights then Highlights.setup() end
  local Blink = optional('t3courier.blink')
  if Blink then Blink.setup() end

  Composer.set_send_handler(function(mode, prompt, refs, root)
    Threads.launch(mode, prompt, refs, root, function(id)
      if id then Composer.close() end
    end)
  end)

  Threads.setup {
    on_settled = function(thread, res)
      local Merge = optional('t3courier.merge')
      if Merge then pcall(Merge.on_settled, thread, res) end
    end,
  }

  map('x', '<leader>cv', function()
    local s, e = vim.fn.line 'v', vim.fn.line '.'
    if s > e then s, e = e, s end
    local bufnr = vim.api.nvim_get_current_buf()
    vim.cmd 'normal! <Esc>'
    Composer.append(Context.capture(bufnr, s, e))
  end, 'stage visual selection in composer')

  map('n', '<leader>cl', function()
    Composer.append(Context.line_ref(0, vim.fn.line '.', nil), { focus = false })
  end, 'reference the line under the cursor in the composer')

  map('n', '<leader>co', function() Composer.open() end, 'open/focus composer')
  map('n', '<leader>cc', function() Composer.close() end, 'discard draft and close composer')
  map('n', '<leader>cw', function() Composer.send 'write' end, 'send draft as a write task')
  map('n', '<leader>cr', function() Composer.send 'readonly' end, 'send draft as a readonly task')

  local Picker = optional('t3courier.picker')
  if Picker then map('n', '<leader>tt', function() Picker.open() end, 'thread picker') end
  local Overlook = optional('t3courier.overlook')
  if Overlook then
    map('n', '<leader>to', function() Overlook.open() end, 'overlook: read the agent answer')
  end
  local AnomalyCenter = optional('t3courier.anomaly_center')
  if AnomalyCenter then
    map('n', '<leader>ta', function() AnomalyCenter.open() end, 'anomaly center')
  end
  local Merge = optional('t3courier.merge')
  if Merge then map('n', '<leader>tr', function() Merge.start() end, 'merge / port back changes') end

  pcall(function()
    require('which-key').add { { '<leader>c', group = '[C]omposer / T3' } }
  end)

  vim.api.nvim_create_user_command('T3CourierComposer', function() Composer.open() end, {})
  vim.api.nvim_create_user_command('T3CourierClose', function() Composer.close() end, {})
  vim.api.nvim_create_user_command('T3CourierSend', function(opts)
    Composer.send(opts.args == 'readonly' and 'readonly' or 'write')
  end, { nargs = '?', complete = function() return { 'write', 'readonly' } end })
  vim.api.nvim_create_user_command('T3CourierStop', function() MCP.stop() end, {})

  ready = true
  return true
end

function M.is_ready()
  return ready
end

return M
