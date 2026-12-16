local MCP = require('t3courier.mcp')
local Credentials = require('t3courier.credentials')
local Notify = require('t3courier.notify')
local Composer = require('t3courier.composer')
local Context = require('t3courier.context')
local Threads = require('t3courier.threads')
local State = require('t3courier.state')
local Util = require('t3courier.util')

local M = {}
local ready = false

local function optional(name)
  local ok, mod = pcall(require, name)
  return ok and mod or nil
end

local function map(mode, lhs, fn, desc)
  vim.keymap.set(mode, lhs, fn, { desc = '[T3] ' .. desc, silent = true })
end

local Pair = require('t3courier.pair')
local commands_registered = false
local credential_watcher = nil
local last_token = nil
local setup_opts = nil

local function activate()
  if ready then return true end

  local Highlights = optional('t3courier.highlights')
  if Highlights then Highlights.setup() end
  local Blink = optional('t3courier.blink')
  if Blink then Blink.setup() end

  Composer.set_send_handler(function(mode, prompt, refs, root, done, reply_to)
    if reply_to then
      Threads.send(reply_to, prompt, { mode = mode == 'readonly' and 'read-only' or 'auto', cb = function(ok)
        if done then done() end
        if ok then Composer.close() end
      end })
      return
    end
    Threads.launch(mode, prompt, refs, root, function(id)
      if done then done() end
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
    local sc, ec = vim.fn.col 'v', vim.fn.col '.'
    if s > e or (s == e and sc > ec) then
      s, e, sc, ec = e, s, ec, sc
    end
    local bufnr = vim.api.nvim_get_current_buf()
    vim.cmd 'normal! <Esc>'
    Composer.append(Context.capture(bufnr, s, e, sc, ec))
  end, 'stage visual selection in composer')

  map('n', '<leader>cl', function()
    Composer.append(Context.line_ref(0, vim.fn.line '.', nil), { focus = false })
  end, 'reference the line under the cursor in the composer')

  map('n', '<leader>co', function() Composer.open() vim.cmd 'startinsert' end, 'open/focus composer')
  map('n', '<leader>cc', function() Composer.close() end, 'discard draft and close composer')
  map('n', '<leader>cw', function() Composer.send 'write' end, 'send draft as a write task')
  map('n', '<leader>cr', function() Composer.send 'readonly' end, 'send draft as a readonly task')
  map('n', '<leader>tm', function()
    local root = Util.root() or vim.fn.getcwd()
    local newest
    for _, thread in pairs(State.threads(root)) do
      if not newest or (thread.started_at or 0) > (newest.started_at or 0) then newest = thread end
    end
    if not newest then Notify.report('No thread to reply to') return end
    Composer.reply(newest.id)
  end, 'compose a reply in the newest thread')

  local Picker = optional('t3courier.picker')
  if Picker then map('n', '<leader>tt', function() Picker.open() end, 'thread picker') end
  local Overlook = optional('t3courier.overlook')
  if Overlook then
    map('n', '<leader>ta', function() Overlook.open() end, 'open the latest answer')
  end
  local Merge = optional('t3courier.merge')
  if Merge then
    map('n', '<leader>tr', function() Merge.start() end, 'merge / port back changes')
    map('n', '<leader>tx', function() Merge.cancel() end, 'cancel an in-progress merge')
  end

  pcall(function()
    require('which-key').add { { '<leader>c', group = '[C]omposer / T3' } }
  end)

  vim.api.nvim_create_user_command('T3CourierStop', function() MCP.stop() end, {})

  ready = true
  return true
end

-- Pairing is often done by an agent in a separate process. Watching the
-- credential file lets an already-running Neovim pick it up without a restart.
local function watch_credentials()
  if credential_watcher then return end
  local creds = Credentials.read()
  last_token = creds and creds.token or nil
  credential_watcher = vim.uv.new_timer()
  credential_watcher:start(2000, 2000, vim.schedule_wrap(function()
    local current = Credentials.read()
    local token = current and current.token or nil
    if token == last_token then return end
    last_token = token
    MCP.setup(setup_opts or {})
    if token then
      activate()
      Notify.done('T3 Code pairing detected — keymaps are ready')
    else
      ready = false
      Notify.report('T3 Code pairing removed — run :T3CourierPair')
    end
  end))
end

-- Available even when unpaired, so a fresh install can set itself up.
local function register_commands()
  if commands_registered then return end
  commands_registered = true

  vim.api.nvim_create_user_command('T3CourierPair', function()
    Pair.pair(function(ok, detail)
      if ok then
        Notify.done(('Paired with T3 Code — valid 30 days · %s'):format(
          detail.expiresAt or 'unknown'))
        activate()
      else
        Notify.error('Pairing failed: ' .. tostring(detail))
      end
    end)
  end, { nargs = 0 })

  vim.api.nvim_create_user_command('T3CourierStatus', function()
    local info = Pair.status()
    if not info then
      Notify.report('T3 Courier is not paired — run :T3CourierPair, or ask a T3 agent to set it up')
      return
    end
    Notify.report(('paired · expires %s · %s'):format(
      info.expiresAt or 'unknown', info.path))
  end, {})

  vim.api.nvim_create_user_command('T3CourierUnpair', function()
    Pair.unpair(function(ok, detail)
      ready = false
      if ok then Notify.done('T3 Courier unpaired: ' .. detail)
      else Notify.error('Unpair failed: ' .. tostring(detail)) end
    end)
  end, {})
end

function M.setup(opts)
  if ready and not opts then return true end
  setup_opts = opts
  MCP.setup(opts or {})
  register_commands()
  watch_credentials()
  if not MCP.configured() then
    Notify.report('T3 Courier is not paired — run :T3CourierPair, or ask a T3 agent to set it up')
    return false
  end
  return activate()
end

function M.is_ready()
  return ready
end

return M
