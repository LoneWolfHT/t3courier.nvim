local State = require('t3courier.state')
local Notify = require('t3courier.notify')
local Credentials = require('t3courier.credentials')

local M = {}

local DEFAULT_URL = 'http://127.0.0.1:3773/mcp'
local config = {
  url = nil, token = nil, project_id = nil,
  access = nil, expires_at = nil,
}
local next_id = 1
local streams = {}
local handled = {} -- stream name -> handler -> recent event ids
local stopped = false
local credential_generation = 0

function M.stopped()
  return stopped
end

function M.credential_generation()
  return credential_generation
end

local function invalidate_lead()
  local ok, Lead = pcall(require, 't3courier.lead')
  if ok then pcall(Lead.invalidate) end
end
local auth_file = nil

-- T3 Code's stateless transport requires this metadata on every request, not
-- just streams; clientInfo is additionally sent on the event stream.
local BASE_META = {
  ['io.modelcontextprotocol/protocolVersion'] = '2026-07-28',
  -- vim.json.encode({}) produces [] on the wire; the server requires an object.
  ['io.modelcontextprotocol/clientCapabilities'] = {
    extensions = { ['io.modelcontextprotocol/events'] = vim.empty_dict() },
  },
}
local EVENT_META = vim.tbl_deep_extend('force', {}, BASE_META, {
  ['io.modelcontextprotocol/clientInfo'] = { name = 't3courier.nvim', version = '0.1.0' },
})

local function remove_auth_file()
  if auth_file then pcall(vim.uv.fs_unlink, auth_file) auth_file = nil end
end

-- Keep the bearer token out of the process argument list (visible via ps).
-- A per-process path avoids one Neovim instance unlinking another's file.
local function auth_header()
  if not config.token then return nil end
  if auth_file then return auth_file end
  local dir = vim.fn.stdpath 'cache'
  vim.fn.mkdir(dir, 'p')
  local path = vim.fs.joinpath(dir, ('t3courier-auth.%d'):format(vim.fn.getpid()))
  pcall(vim.uv.fs_unlink, path)
  local f = vim.uv.fs_open(path, 'w', 384) -- 0600
  if not f then return nil end
  vim.uv.fs_write(f, 'Authorization: Bearer ' .. config.token, 0)
  vim.uv.fs_close(f)
  auth_file = path
  return auth_file
end

function M.setup(opts)
  opts = opts or {}
  stopped = false
  credential_generation = credential_generation + 1
  -- The credentials file is the primary source; opts/env remain explicit
  -- overrides for tests and advanced setups. There is no .env file.
  local creds = Credentials.read()
  config.url = opts.url or vim.env.T3_MCP_URL or (creds and creds.url) or DEFAULT_URL
  config.token = opts.token or vim.env.T3_MCP_TOKEN or (creds and creds.token)
  config.project_id = opts.project_id or vim.env.T3_PROJECT_ID
  config.access = creds and creds.access or nil
  config.expires_at = creds and creds.expiresAt or nil
  remove_auth_file()
  auth_header()
end

function M.configured()
  local url = config.url or vim.env.T3_MCP_URL
  local token = config.token or vim.env.T3_MCP_TOKEN
  return url ~= nil and url ~= '' and token ~= nil and token ~= ''
end

function M.url()
  return config.url or vim.env.T3_MCP_URL or DEFAULT_URL
end

function M.access()
  return config.access
end

function M.expires_at()
  return config.expires_at
end

-- Called by the pairing flow after it writes the credential file, so the
-- running Neovim can use the new token without a restart.
function M.set_credentials(creds)
  M.stop() -- close old-event streams and clear dedupe before new credentials
  stopped = false
  credential_generation = credential_generation + 1
  invalidate_lead()
  config.url = creds.url or config.url or DEFAULT_URL
  config.token = creds.token
  config.access = creds.access
  config.expires_at = creds.expiresAt
  remove_auth_file()
  auth_header()
end

function M.clear_credentials()
  M.stop()
  credential_generation = credential_generation + 1
  invalidate_lead()
  config.token = nil
  config.access = nil
  config.expires_at = nil
  remove_auth_file()
end

function M.project_id()
  return config.project_id
end

local function normalize_root(path)
  return (vim.fs.normalize(path or ''):gsub('/+$', ''))
end

-- Outside MCP clients must pass an environment id to project/model tools.
-- Any thread link has the form t3-thread://v2/<environmentId>/<threadId>.
function M.environment_id(cb)
  if vim.env.T3_ENV_ID then cb(vim.env.T3_ENV_ID) return end
  M.tool('t3_thread_list', { allProjects = true, limit = 1 }, function(res, err)
    if err or type(res) ~= 'table' then cb(nil) return end
    local thread = res.threads and res.threads[1]
    local link = thread and thread.link
    local id = link and (link:match('t3%-thread://v2/([^/]+)/') or link:match('/threads/([^/]+)/'))
    cb(id or nil)
  end)
end

-- Pick a model from T3's catalog. No user choice is exposed.
function M.default_model(cb)
  M.environment_id(function(env)
    local args = {}
    if env then args.environmentId = env end
    M.tool('orchestrator_capabilities', args, function(res, err)
      if err or type(res) ~= 'table' then cb(nil) return end
      local chosen
      for _, provider in ipairs(res.providers or {}) do
        if provider.canRunChildTask then
          for _, model in ipairs(provider.models or {}) do
            chosen = { instanceId = provider.providerInstanceId, model = model.id }
            if model.favorite then return cb(chosen) end
          end
          if chosen then break end
        end
      end
      cb(chosen)
    end)
  end)
end

local function contains(parent, child)
  parent, child = normalize_root(parent), normalize_root(child)
  return child == parent or child:sub(1, #parent + 1) == parent .. '/'
end

-- Look up an already-registered project without creating or tracking anything.
-- Safe to call from passive UI paths such as the composer model label.
function M.find_project(root, cb)
  M.environment_id(function(env)
    local args = {}
    if env then args.environmentId = env end
    M.tool('t3_project_list', args, function(res, err)
      if err then cb(nil, err) return end
      for _, project in ipairs(res and res.projects or {}) do
        local workspace = project.workspaceRoot or project.workspace_root
        if workspace and contains(workspace, root) then cb(project.id) return end
        for _, folder in ipairs(project.trackedFolders or {}) do
          if folder.path and normalize_root(folder.path) == normalize_root(root) then
            cb(project.id) return
          end
        end
      end
      cb(nil)
    end)
  end)
end

-- Find the T3 project that owns this checkout. A directory inside an existing
-- project becomes a tracked folder of that project instead of a new project.
function M.ensure_project(root, cb)
  M.environment_id(function(env)
  local list_args = {}
  if env then list_args.environmentId = env end
  M.tool('t3_project_list', list_args, function(res, err)
    if not err and type(res) == 'table' then
      for _, project in ipairs(res.projects or {}) do
        local workspace = project.workspaceRoot or project.workspace_root
        if workspace and contains(workspace, root) then
          for _, folder in ipairs(project.trackedFolders or {}) do
            if normalize_root(folder.path) == normalize_root(root) then cb(project.id) return end
          end
          if normalize_root(workspace) == normalize_root(root) then cb(project.id) return end
          local update = { projectId = project.id, trackFolders = {
            { path = root, name = vim.fs.basename(root) },
          } }
          if env then update.environmentId = env end
          M.tool('t3_project_update', update, function(_, uerr)
            if uerr then Notify.report('Could not track folder in T3 project: ' .. tostring(uerr)) end
            cb(project.id)
          end)
          return
        end
      end
    end
    local create_args = { workspaceRoot = root, title = vim.fs.basename(root) }
    if env then create_args.environmentId = env end
    M.tool('t3_project_create', create_args, function(created, cerr)
      if cerr or type(created) ~= 'table' then
        cb(nil, cerr or 'project creation failed')
        return
      end
      cb(created.id or created.projectId)
    end)
  end)
  end)
end

local function parse_payload(body)
  if not body or body == '' then return nil end
  body = body:gsub('^\239\187\191', '')
  if body:match '^%s*{' then
    local ok, obj = pcall(vim.json.decode, body)
    if ok then return obj end
  end
  local result
  for line in body:gmatch '[^\r\n]+' do
    local data = line:match '^data:%s*(.+)$'
    if data and data ~= '[DONE]' then
      local ok, obj = pcall(vim.json.decode, data)
      if ok then result = obj end
    end
  end
  return result
end

local function tool_result(result)
  if type(result) ~= 'table' then return nil end
  if result.structuredContent then return result.structuredContent end
  local content = result.content or {}
  for _, item in ipairs(content) do
    if item.type == 'text' and item.text then
      local ok, obj = pcall(vim.json.decode, item.text)
      if ok then return obj end
      return item.text
    end
  end
  return result
end

local function error_text(result)
  if type(result) ~= 'table' then return tostring(result) end
  if result.error and result.error.message then return result.error.message end
  local content = result.content or {}
  for _, item in ipairs(content) do
    if item.type == 'text' and item.text then return item.text end
  end
  return 'MCP call failed'
end

function M.call(method, params, cb, opts)
  opts = opts or {}
  if not M.configured() then
    vim.schedule(function() cb(nil, 'T3 MCP is not paired: run :T3CourierPair, or ask a T3 agent to set up t3courier') end)
    return
  end
  local id = next_id
  next_id = next_id + 1
  params = vim.tbl_deep_extend('force', {}, params or {}, { _meta = opts.events and EVENT_META or BASE_META })

  local args = {
    'curl', '-sS', '-N', '--fail-with-body', '--connect-timeout', '10',
    '--max-time', opts.stream and '0' or '30', '-X', 'POST', config.url,
    '-H', 'Content-Type: application/json',
    '-H', 'Accept: application/json, text/event-stream',
  }
  local auth = auth_header()
  if config.token and not auth then
    vim.schedule(function() cb(nil, 'Cannot write MCP auth file') end)
    return
  end
  if auth then
    args[#args + 1] = '-H'
    args[#args + 1] = '@' .. auth
  end
  vim.list_extend(args, {
    '-H', 'mcp-protocol-version: 2026-07-28',
    '-H', 'mcp-method: ' .. method,
  })
  -- T3 Code's stateless MCP transport requires mcp-name to match params.name.
  local routing = (method == 'tools/call' or method == 'events/stream') and params and params.name
  if routing then
    args[#args + 1] = '-H'
    args[#args + 1] = 'mcp-name: ' .. routing
  end
  args[#args + 1] = '--data-binary'
  args[#args + 1] = '@-'

  local stdout
  if opts.on_chunk then
    -- libuv callbacks are fast events; all Neovim API/Vimscript calls must be
    -- deferred to the main event loop.
    stdout = vim.schedule_wrap(function(err, chunk)
      if not err then opts.on_chunk(err, chunk) end
    end)
  end

  local handle = vim.system(args, {
    stdin = vim.json.encode({ jsonrpc = '2.0', id = id, method = method, params = params or {} }),
    stdout = stdout,
  }, vim.schedule_wrap(function(out)
    if out.code ~= 0 then
      local body = vim.trim(out.stdout or '')
      local err_line = out.stderr and vim.trim(out.stderr) or ''
      local detail = (body ~= '' and body)
        or (err_line ~= '' and err_line)
        or ('curl exited ' .. out.code)
      if detail:find('invalid_mcp_credential', 1, true) then
        detail = detail .. ' — pairing expired or was revoked; run :T3CourierPair'
      end
      cb(nil, detail)
      return
    end
    if opts.stream then
      cb(nil, nil)
      return
    end
    local response = parse_payload(out.stdout)
    if not response then cb(nil, 'Empty MCP response') return end
    if response.error then cb(nil, error_text(response)) return end
    cb(response.result, nil)
  end))
  return handle
end

function M.tool(name, arguments, cb)
  M.call('tools/call', { name = name, arguments = arguments or {} }, function(result, err)
    if err then cb(nil, err) return end
    if result and result.isError then cb(nil, error_text(result)) return end
    cb(tool_result(result), nil)
  end)
end

-- Settle a finished thread in T3's own list and keep courier threads grouped.
function M.settle_thread(thread_id)
  if not thread_id then return end
  M.tool('t3_thread_organize', { threadId = thread_id, action = 'settle' }, function(_, err)
    if err then Notify.report('Could not settle T3 thread: ' .. tostring(err)) end
  end)
  M.tool('t3_thread_group', {
    threadId = thread_id,
    action = 'group',
    group = { id = 't3courier', name = 't3courier' },
  }, function() end)
end

-- Plain HTTP POST for T3's MCP OAuth endpoints. Unlike M.call this carries no
-- MCP headers or _meta, and it returns the raw body so callers can parse either
-- JSON or a form-encoded response. curl callbacks are deferred to the main loop.
function M.http_post(url, body, content_type, cb)
  local args = {
    'curl', '-sS', '--fail-with-body', '--connect-timeout', '10', '--max-time', '30',
    '-X', 'POST', url, '-H', 'Content-Type: ' .. content_type,
    '-H', 'Accept: application/json', '--data-binary', '@-',
  }
  vim.system(args, { stdin = body }, vim.schedule_wrap(function(out)
    if out.code ~= 0 then
      local detail = vim.trim(out.stdout or '')
      if detail == '' then detail = vim.trim(out.stderr or '') end
      cb(nil, detail ~= '' and detail or ('curl exited ' .. out.code))
      return
    end
    cb(out.stdout or '')
  end))
end

local function handle_notification(name, message, handlers, stream)
  local method = message.method or ''
  local params = message.params or {}
  if method == 'notifications/events/active' then
    if stream then stream.healthy = true end
    if params.truncated then
      Notify.error('T3 event cursor fell behind; some thread events were missed')
    end
    if params.cursor then State.set_cursor(name, params.cursor) end
    if M._on_active then pcall(M._on_active) end
  elseif method == 'notifications/events/event' then
    if params.data then
      -- Each handler gets its own dedupe set: a throwing handler reconnects the
      -- stream, but replay must not re-run handlers that already succeeded.
      handled[name] = handled[name] or {}
      local event_id = params.eventId or params.cursor or message.id
      for _, handler in ipairs(handlers) do
        local seen = handled[name][handler] or {}
        handled[name][handler] = seen
        if not (event_id and seen[event_id]) then
          local ok, err = pcall(handler, params.data, params)
          if not ok then
            Notify.error('T3 event handler failed: ' .. tostring(err))
            return 'handler_failed' -- caller reconnects from this cursor
          end
          -- Settle handlers do async reads before persisting state; leaving
          -- those events unmarked lets a reconnect retry a transient failure.
          if event_id and name ~= 'thread.run_settled' then
            seen[event_id] = true
            local count = 0
            for _ in pairs(seen) do count = count + 1 end
            if count > 500 then for key in pairs(seen) do seen[key] = nil end end
          end
        end
      end
    end
    if stream then stream.healthy = true end
    if params.cursor then State.set_cursor(name, params.cursor) end
  elseif method == 'notifications/events/error' then
    Notify.error('T3 event stream error: ' .. tostring(params.error and params.error.message or 'unknown'))
  elseif method == 'notifications/events/terminated' then
    Notify.error('T3 event stream terminated: ' .. tostring(params.error and params.error.code or 'unknown'))
  end
end

function M.subscribe(name, on_event)
  local stream = streams[name]
  if stream then
    for _, handler in ipairs(stream.handlers) do
      if handler == on_event then return stream end
    end
    stream.handlers[#stream.handlers + 1] = on_event
    return stream
  end
  stream = { generation = 0, stopped = false, handlers = { on_event } }
  streams[name] = stream

  local start
  local function reconnect(delay)
    if stream.stopped then return end
    stream.generation = stream.generation + 1 -- invalidate in-flight callbacks
    if stream.handle and stream.handle.kill then pcall(stream.handle.kill, stream.handle) end
    stream.healthy = false
    if stream.timer then
      stream.timer:stop()
      stream.timer:close()
    end
    stream.timer = vim.uv.new_timer()
    stream.timer:start(delay, 0, vim.schedule_wrap(function() start() end))
  end

  start = function()
    if stream.stopped then return end
    stream.generation = stream.generation + 1
    local generation = stream.generation
    local buf, data_lines = '', {}

    local function dispatch(message)
      if generation ~= stream.generation or stream.stopped then return end
      if type(message) ~= 'table' then return end
      local ok, result = pcall(handle_notification, name, message, stream.handlers, stream)
      if ok and result == 'handler_failed' then
        -- Do not advance the cursor past a failed event: reconnect from it.
        stream.failures = (stream.failures or 0) + 1
        reconnect(math.min(30000, 1000 * (2 ^ math.min(stream.failures - 1, 5))))
      end
    end

    local function process()
      while true do
        local line, rest = buf:match '^([^\n]*)\n(.*)$'
        if not line then break end
        buf = rest
        line = line:gsub('\r$', '')
        if line == '' then
          local data = table.concat(data_lines, '\n')
          data_lines = {}
          if data ~= '' and data ~= '[DONE]' then
            local ok, message = pcall(vim.json.decode, data)
            if ok then dispatch(message) end
          end
        elseif line:match '^data:' then
          data_lines[#data_lines + 1] = (line:match '^data:%s*(.*)$')
        end
      end
    end

    local handle = M.call('events/stream', {
      name = name, cursor = State.cursor(name), heartbeatMs = 30000,
    }, function(_, err)
      if stream.stopped or generation ~= stream.generation then return end
      if err then
        stream.failures = (stream.failures or 0) + 1
        Notify.error('T3 event stream dropped: ' .. err)
      else
        stream.failures = 0
      end
      local delay = stream.failures == 0 and 1000
        or math.min(30000, 1000 * (2 ^ math.min(stream.failures - 1, 5)))
      reconnect(delay)
    end, {
      stream = true,
      events = true,
      on_chunk = function(_, chunk)
        if chunk and generation == stream.generation then
          buf = buf .. chunk
          process()
        end
      end,
    })
    stream.handle = handle
  end

  stream.start = start
  start()
  return stream
end

function M.stop()
  stopped = true
  for _, stream in pairs(streams) do
    stream.stopped = true
    if stream.handle and stream.handle.kill then pcall(stream.handle.kill, stream.handle) end
    if stream.timer then
      stream.timer:stop()
      stream.timer:close()
    end
  end
  streams = {}
  handled = {}
  remove_auth_file()
end

vim.api.nvim_create_autocmd('VimLeavePre', { callback = remove_auth_file })

return M
