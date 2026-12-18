local MCP = require('t3courier.mcp')
local Credentials = require('t3courier.credentials')
local Notify = require('t3courier.notify')
local Composer = require('t3courier.composer')
local Context = require('t3courier.context')
local Threads = require('t3courier.threads')
local Lead = require('t3courier.lead')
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
local thread_reconcile_timer = nil
local last_token = nil
local setup_opts = nil

local function activate()
  State.acquire()
  if State.blocked() then
    Notify.error('T3 Courier is disabled: another Neovim instance owns this state file')
    return false
  end
  if ready then return true end

  local Highlights = optional('t3courier.highlights')
  if Highlights then Highlights.setup() end
  local Blink = optional('t3courier.blink')
  if Blink then Blink.setup() end

  Composer.set_model_hook(function(root, cb) Lead.model_label(root, cb) end)

  Composer.set_send_handler(function(mode, prompt, refs, root, done, reply_to, bufnr)
    local Save = optional('t3courier.save')
    local saved_files = {}
    if Save then
      local ok, files = pcall(Save.all, root)
      if ok and files then saved_files = files end
    end
    if reply_to and State.readonly(reply_to) then
      Lead.reply(root, reply_to, prompt, refs, function(comp)
        if done then done(comp ~= nil) end
        if comp then Composer.close(bufnr) end
      end)
      return
    end
    if reply_to then
      Threads.send(reply_to, prompt, { mode = 'auto', cb = function(ok)
        if done then done(ok) end
        if ok then Composer.close(bufnr) end
      end })
      return
    end
    if mode == 'readonly' then
      Lead.send(root, prompt, refs, { cb = function(comp)
        if done then done(comp ~= nil) end
        if comp then Composer.close(bufnr) end
      end })
      return
    end
    Threads.launch(mode, prompt, refs, root, function(id)
      if done then done(id ~= nil) end
      if id then Composer.close(bufnr) end
    end, saved_files)
  end)

  Lead.setup()
  vim.defer_fn(function()
    if MCP.stopped() then return end
    pcall(Lead.reconcile)
    for id in pairs(State.pending_writes()) do pcall(Threads.reconcile_write, id) end
    for root in pairs(State.all().projects or {}) do pcall(Threads.reconcile, root) end
  end, 500)
  if not thread_reconcile_timer then
    thread_reconcile_timer = vim.uv.new_timer()
    thread_reconcile_timer:start(30000, 30000, vim.schedule_wrap(function()
      if not ready or MCP.stopped() then return end
      for root in pairs(State.all().projects or {}) do
        pcall(Threads.reconcile, root)
      end
    end))
  end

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
  map('n', '<leader>cc', function() Composer.close(nil, true) end, 'discard draft and close composer')
  local function send_or_open(mode)
    if Composer.is_open() then Composer.send(mode)
    else Composer.open(nil, mode) end
  end
  map('n', '<leader>cw', function() send_or_open 'write' end, 'send write draft (or open one pre-armed)')
  map('n', '<leader>cr', function() send_or_open 'readonly' end,
    'send readonly draft (or open one pre-armed)')
  map('n', '<leader>cm', function()
    local root = Util.root() or vim.fn.getcwd()
    local newest
    for _, thread in pairs(State.threads(root)) do
      local comp = State.readonly(thread.id)
      if not (comp and comp.superseded_by) then
        if not newest or (thread.started_at or 0) > (newest.started_at or 0) then newest = thread end
      end
    end
    if not newest then Notify.report('No thread to reply to') return end
    Composer.reply(newest.id)
    vim.cmd 'startinsert'
  end, 'compose a reply in the newest thread')

  local Picker = optional('t3courier.picker')
  if Picker then map('n', '<leader>ct', function() Picker.open() end, 'thread picker') end
  local Overlook = optional('t3courier.overlook')
  if Overlook then
    map('n', '<leader>ca', function() Overlook.open() end, 'open the latest answer')
  end
  local Merge = optional('t3courier.merge')
  if Merge then
    map('n', '<leader>cR', function() Merge.start() end, 'merge / port back changes')
    map('n', '<leader>cx', function() Merge.cancel() end, 'cancel an in-progress merge')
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
    if State.blocked() then return end
    local current = Credentials.read()
    local token = current and current.token or nil
    if token == last_token then return end
    last_token = token
    ready = false
    MCP.stop()
    MCP.setup(setup_opts or {})
    Lead.invalidate()
    if token then
      if activate() then Notify.done('T3 Code pairing detected — keymaps are ready') end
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
    if State.blocked() then
      Notify.error('T3 Courier is disabled: another Neovim instance owns this state file')
      return
    end
    Pair.pair(function(ok, detail)
      if ok then
        local creds = Credentials.read()
        last_token = creds and creds.token or nil
        Lead.invalidate()
        ready = false
        Notify.done(('Paired with T3 Code — valid 30 days · %s'):format(
          detail.expiresAt or 'unknown'))
        activate()
      else
        Notify.error('Pairing failed: ' .. tostring(detail))
      end
    end)
  end, { nargs = 0 })

  vim.api.nvim_create_user_command('T3CourierStatus', function()
    if State.blocked() then
      Notify.error('T3 Courier is disabled: another Neovim instance owns this state file')
      return
    end
    local info = Pair.status()
    if not info then
      Notify.report('T3 Courier is not paired — run :T3CourierPair, or ask a T3 agent to set it up')
      return
    end
    Notify.report(('paired · expires %s · %s'):format(
      info.expiresAt or 'unknown', info.path))
    local root = Util.root() or vim.fn.getcwd()
    Lead.status(root)
  end, {})

  vim.api.nvim_create_user_command('T3CourierLead', function()
    if not ready then Notify.report('T3 Courier is not paired') return end
    local root = Util.root() or vim.fn.getcwd()
    Lead.ensure(root, function(lead, err)
      if lead then Notify.done(('lead ready · %s'):format(lead.link or lead.id))
      else Notify.error('Lead unavailable: ' .. tostring(err)) end
    end)
  end, {})

  vim.api.nvim_create_user_command('T3CourierUnpair', function()
    if State.blocked() then
      Notify.error('T3 Courier is disabled: another Neovim instance owns this state file')
      return
    end
    Pair.unpair(function(ok, detail)
      last_token = nil
      ready = false
      Lead.invalidate()
      if ok then Notify.done('T3 Courier unpaired: ' .. detail)
      else Notify.error('Unpair failed: ' .. tostring(detail)) end
    end)
  end, {})
end

function M.setup(opts)
  State.acquire()
  if State.blocked() then
    Notify.error('T3 Courier is disabled: another Neovim instance owns this state file')
    return false
  end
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
