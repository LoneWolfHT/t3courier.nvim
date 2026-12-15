local MCP = require('t3courier.mcp')
local State = require('t3courier.state')
local Notify = require('t3courier.notify')
local Util = require('t3courier.util')

local M = {}

local handlers = {}

local function field(res, key)
  if type(res) ~= 'table' then return nil end
  return res[key]
end

local function safe_require(name)
  local ok, mod = pcall(require, name)
  return ok and mod or nil
end

function M.setup(opts)
  handlers = opts or {}
  if not MCP.configured() then return end
  MCP.subscribe('thread.run_settled', function(data) M.on_settled(data) end)
  MCP.subscribe('thread.needs_input', function(data) M.on_input(data) end)
end

function M.title(prompt)
  local line = prompt:match '([^\n]+)' or 'T3 task'
  line = vim.trim(line):gsub('^[#%s]+', '')
  return (#line > 60) and (line:sub(1, 57) .. '...') or (line ~= '' and line or 'T3 task')
end

function M.launch(mode, prompt, refs, root, cb)
  root = root or Util.root() or vim.fn.getcwd()
  local Save = require('t3courier.save')
  local user_files = {}
  for _, path in ipairs(Save.all(root)) do
    user_files[#user_files + 1] = Util.relpath(path, root)
  end
  local args = { title = M.title(prompt), message = prompt }
  local project_id = MCP.project_id()
  if project_id then args.projectId = project_id end
  if mode == 'write' then args.workspaceStrategy = { type = 'worktree' } end

  MCP.tool('t3_thread_launch', args, function(res, err)
    if err then Notify.error('Launch failed: ' .. err) if cb then cb(nil) end return end
    local id = field(res, 'threadId') or field(res, 'id')
    if not id then Notify.error('Launch returned no thread id') if cb then cb(nil) end return end

    local thread = {
      id = id,
      link = field(res, 'link'),
      title = args.title,
      mode = mode,
      root = root,
      user_files = user_files,
      refs = refs or {},
      prompt = prompt,
      status = 'running',
      started_at = os.time(),
      changed = false,
    }
    State.set_thread(id, thread, root)

    local Highlights = safe_require('t3courier.highlights')
    if Highlights then pcall(Highlights.attach, id, refs or {}, root) end
    local Anomaly = safe_require('t3courier.anomaly')
    local function capture(cwd)
      if Anomaly then pcall(Anomaly.capture, id, root, cwd) end
    end

    if mode == 'write' then
      MCP.tool('t3_worktree_status', { threadId = id }, function(status)
        if type(status) == 'table' and status.worktreePath then
          thread.worktree = status.worktreePath
          thread.branch = status.branch
          State.set_thread(id, thread, root)
          capture(status.worktreePath)
        else
          capture(root)
        end
      end)
    else
      capture(root)
    end

    if cb then cb(id) end
  end)
end

function M.read(id, cb)
  MCP.tool('t3_thread_read', { threadId = id }, function(res, err)
    if err then cb(nil, err) return end
    cb(res, nil)
  end)
end

function M.send(id, message, opts)
  opts = opts or {}
  MCP.tool('t3_thread_send', {
    threadId = id,
    message = message,
    mode = opts.mode or 'auto',
  }, function(_, err)
    if err then Notify.error('Send failed: ' .. err) end
    if opts.cb then opts.cb(not err) end
  end)
end

function M.list(cb, root)
  MCP.tool('t3_thread_list', { allProjects = true }, function(res, err)
    if err then cb(nil, err) return end
    local threads = {}
    if type(res) == 'table' then
      for _, item in ipairs(res.threads or res.items or {}) do
        if type(item) == 'table' and item.threadId then
          threads[#threads + 1] = item
        end
      end
    end
    cb(threads, nil)
  end)
end

function M.get(id, root)
  return State.thread(id, root)
end

function M.all(root)
  return State.threads(root)
end

function M.reply_text(res)
  if type(res) ~= 'table' then return nil end
  local messages = res.messages or (res.thread and res.thread.messages) or {}
  for _, message in ipairs(messages) do
    local role = message.role or (message.author and message.author.role)
    if role == 'assistant' or role == 'agent' then
      local text = message.text or message.content or (message.message and message.message.text)
      if type(text) == 'string' then return text end
      if type(text) == 'table' then
        for _, part in ipairs(text) do
          if type(part) == 'string' then return part end
          if type(part) == 'table' and part.text then return part.text end
        end
      end
    end
  end
  return nil
end

function M.on_input(data)
  local id = data.threadId or data.id
  local thread = State.thread(id)
  if not thread then return end
  thread.status = 'input'
  State.set_thread(id, thread, thread.root)
  Notify.input(('%s is waiting for your input · <leader>to'):format(thread.title))
  local Highlights = safe_require('t3courier.highlights')
  if Highlights then pcall(Highlights.update, id, 'input', thread.root) end
end

function M.on_settled(data)
  local id = data.threadId or data.id
  local thread = State.thread(id)
  if not thread then return end
  if thread.notified then return end

  M.read(id, function(res, err)
    if err then return end
    thread.notified = true
    local outcome = data.outcome or 'completed'
    thread.status = outcome == 'completed' and 'done' or 'settled'
    thread.reply = M.reply_text(res)

    local function finish(changed)
      thread.changed = changed
      State.set_thread(id, thread, thread.root)

      local Highlights = safe_require('t3courier.highlights')
      if Highlights then pcall(Highlights.update, id, thread.status, thread.root) end

      local function notify_done()
        if changed then
          Notify.changes(('%s finished — files changed · <leader>to'):format(thread.title))
        else
          Notify.done(('%s finished'):format(thread.title))
        end
        if handlers.on_settled then handlers.on_settled(thread, res) end
      end

      local Merge = safe_require('t3courier.merge')
      if not Merge then notify_done() return end
      pcall(Merge.collect, thread, function(agent_files)
        thread.agent_files = agent_files
        State.set_thread(id, thread, thread.root)
        local overlap = false
        for _, path in ipairs(agent_files) do
          if vim.tbl_contains(thread.user_files or {}, path) then overlap = true end
        end
        if overlap then
          Notify.overlap('agent changes overlap your edits · <leader>tr')
        end
        notify_done()
      end)
    end

    local Anomaly = safe_require('t3courier.anomaly')
    if Anomaly then
      pcall(Anomaly.check, id, thread.root, finish)
    else
      finish(false)
    end
  end)
end

return M
