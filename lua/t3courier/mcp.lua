local State = require('t3courier.state')
local Notify = require('t3courier.notify')

local M = {}

local config = { url = nil, token = nil, project_id = nil }
local next_id = 1
local streams = {}

local EVENT_META = {
  ['io.modelcontextprotocol/protocolVersion'] = '2026-07-28',
  ['io.modelcontextprotocol/clientCapabilities'] = { extensions = { ['io.modelcontextprotocol/events'] = {} } },
  ['io.modelcontextprotocol/clientInfo'] = { name = 't3courier.nvim', version = '0.1.0' },
}

function M.load_env()
  local path = vim.fs.joinpath(vim.fn.stdpath 'config', '.env')
  local file = io.open(path, 'r')
  if not file then return end
  for line in file:lines() do
    local key, value = line:match '^%s*([%w_]+)%s*=%s*(.-)%s*$'
    if key and key:match '^T3_' then
      value = value:gsub('^["\']', ''):gsub('["\']$', '')
      if vim.env[key] == nil and value ~= '' then vim.env[key] = value end
    end
  end
  file:close()
end

function M.setup(opts)
  opts = opts or {}
  M.load_env()
  config.url = opts.url or vim.env.T3_MCP_URL
  config.token = opts.token or vim.env.T3_MCP_TOKEN
  config.project_id = opts.project_id or vim.env.T3_PROJECT_ID
end

function M.configured()
  local url = config.url or vim.env.T3_MCP_URL
  local token = config.token or vim.env.T3_MCP_TOKEN
  return url ~= nil and url ~= '' and token ~= nil and token ~= ''
end

function M.project_id()
  return config.project_id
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
    cb(nil, 'T3 MCP is not configured: set T3_MCP_URL and T3_MCP_TOKEN')
    return
  end
  local id = opts.id or next_id
  if not opts.id then next_id = next_id + 1 end
  if opts.events then params = vim.tbl_deep_extend('force', {}, params or {}, { _meta = EVENT_META }) end

  local args = {
    'curl', '-sS', '-X', 'POST', config.url,
    '-H', 'Content-Type: application/json',
    '-H', 'Accept: application/json, text/event-stream',
    '-H', 'Authorization: Bearer ' .. config.token,
    '-H', 'mcp-protocol-version: 2026-07-28',
    '-H', 'mcp-method: ' .. method,
    '--data-binary', '@-',
  }

  local handle = vim.system(args, {
    stdin = vim.json.encode({ jsonrpc = '2.0', id = id, method = method, params = params or {} }),
    stdout = opts.on_chunk,
  }, function(out)
    if out.code ~= 0 then
      cb(nil, (out.stderr and out.stderr ~= '' and out.stderr) or ('curl exited ' .. out.code))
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
  end)
  return handle
end

function M.tool(name, arguments, cb)
  M.call('tools/call', { name = name, arguments = arguments or {} }, function(result, err)
    if err then cb(nil, err) return end
    if result and result.isError then cb(nil, error_text(result)) return end
    cb(tool_result(result), nil)
  end)
end

local function handle_notification(name, message, on_event)
  local method = message.method or ''
  local params = message.params or {}
  if method == 'notifications/events/active' then
    if params.truncated then
      Notify.error('T3 event cursor fell behind; some thread events were missed')
    end
    if params.cursor then State.set_cursor(name, params.cursor) end
  elseif method == 'notifications/events/event' then
    if params.cursor then State.set_cursor(name, params.cursor) end
    if params.data then on_event(params.data, params) end
  elseif method == 'notifications/events/terminated' then
    Notify.error('T3 event stream terminated: ' .. tostring(params.error and params.error.code or 'unknown'))
  end
end

function M.subscribe(name, on_event)
  if streams[name] then return streams[name] end
  local stream = { generation = 0, stopped = false }
  streams[name] = stream

  local function start()
    if stream.stopped then return end
    stream.generation = stream.generation + 1
    local generation = stream.generation
    local buffer = ''
    local params = { name = name, cursor = State.cursor(name), heartbeatMs = 30000 }

    local function process()
      while true do
        local line, rest = buffer:match '^([^\n]*)\n(.*)$'
        if not line then break end
        buffer = rest
        local data = line:match '^data:%s*(.+)$'
        if data and data ~= '[DONE]' then
          local ok, message = pcall(vim.json.decode, data)
          if ok and type(message) == 'table' then
            pcall(handle_notification, name, message, on_event)
          end
        end
      end
    end

    local handle = M.call('events/stream', params, function(_, err)
      if stream.stopped or generation ~= stream.generation then return end
      if err and not err:match '^curl exited 0' then
        Notify.error('T3 event stream dropped: ' .. err)
      end
      local delay = math.min(30000, 1000 * (2 ^ math.min(generation - 1, 5)))
      if stream.timer then stream.timer:stop() end
      stream.timer = vim.uv.new_timer()
      stream.timer:start(delay, 0, vim.schedule_wrap(start))
    end, {
      id = 1000 + math.random(1, 100000),
      stream = true,
      events = true,
      on_chunk = function(_, chunk)
        if chunk and generation == stream.generation then
          buffer = buffer .. chunk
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
  for _, stream in pairs(streams) do
    stream.stopped = true
    if stream.handle and stream.handle.kill then pcall(stream.handle.kill, stream.handle) end
    if stream.timer then stream.timer:stop() end
  end
  streams = {}
end

return M
