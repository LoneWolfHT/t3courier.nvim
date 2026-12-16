local MCP = require('t3courier.mcp')
local State = require('t3courier.state')
local Notify = require('t3courier.notify')
local Util = require('t3courier.util')
local Patch = require('t3courier.patch')

local M = {}

local handlers = {}
local settle_seq = 0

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
  MCP.subscribe('thread.run_settled', function(data, params) M.on_settled(data, params) end)
  MCP.subscribe('thread.needs_input', function(data, params) M.on_input(data, params) end)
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
  if mode == 'write' then
    args.workspaceStrategy = { type = 'worktree', baseRef = 'HEAD' }
  else
    args.runtimeMode = 'read-only'
  end

  local function launch(patch)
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
    }
    State.set_thread(id, thread, root)

    local Highlights = safe_require('t3courier.highlights')
    if Highlights then pcall(Highlights.attach, id, refs or {}, root) end

    local function ready()
      if cb then cb(id) end
    end

    local function after_worktree()
      local function finish_worktree()
        local Merge = safe_require('t3courier.merge')
        if Merge and Merge.capture_base and thread.worktree then
          pcall(Merge.capture_base, thread, ready)
        else
          ready()
        end
      end
      finish_worktree()
    end

    if mode == 'write' then
      local attempts = 0
      local function list_worktree()
        attempts = attempts + 1
        MCP.tool('t3_worktree_list', { threadId = id }, function(status, status_err)
          if status_err then Notify.error('Worktree status: ' .. status_err) end
          if type(status) == 'table' then
            for _, ref in ipairs(status.refs or {}) do
              if type(ref) == 'table' and ref.worktreePath and ref.name
                  and ((ref.current and ref.name:match('^t3/'))
                    or (attempts >= 12 and ref.current)) then
                thread.worktree = ref.worktreePath
                thread.branch = ref.name
                break
              end
            end
          end
          if thread.worktree then
            State.set_thread(id, thread, root)
            after_worktree()
          elseif attempts < 12 then
            vim.defer_fn(list_worktree, 500)
          else
            ready()
          end
        end)
      end
      list_worktree()
    else
      ready()
    end
    end)
  end

  local function with_project()
    if mode == 'write' then
      Patch.commit(root, function(sha)
        args.workspaceStrategy.baseRef = sha or 'HEAD'
        launch(nil)
      end)
    else
      launch(nil)
    end
  end

  MCP.ensure_project(root, function(id, err)
    if id then
      args.projectId = id
    elseif err then
      Notify.error('Project lookup: ' .. err)
    end
    MCP.default_model(function(model)
      if model then args.modelSelection = model end
      with_project()
    end)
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
  for i = #messages, 1, -1 do
    local message = messages[i]
    local role = message.role or (message.author and message.author.role)
    if role == 'assistant' or role == 'agent' then
      local text = message.text or message.content or (message.message and message.message.text)
      local parts = {}
      if type(text) == 'string' then parts = { text }
      elseif type(text) == 'table' then
        for _, part in ipairs(text) do
          if type(part) == 'string' then parts[#parts + 1] = part
          elseif type(part) == 'table' and part.text then parts[#parts + 1] = part.text end
        end
      end
      if #parts > 0 then return table.concat(parts, '\n') end
    end
  end
  return nil
end

function M.on_input(data)
  local id = data.threadId or data.id
  local thread = State.find_thread(id)
  if not thread then return end
  local root = thread.root
  thread.status = 'input'
  State.set_thread(id, thread, root)
  Notify.input(('%s is waiting for your input · <leader>ta'):format(thread.title))
  local Highlights = safe_require('t3courier.highlights')
  if Highlights then pcall(Highlights.update, id, 'input', root) end
end

function M.on_settled(data, params)
  local id = data.threadId or data.id
  local thread = State.find_thread(id)
  if not thread then return end
  local root = thread.root
  settle_seq = settle_seq + 1
  local marker = (params and (params.eventId or params.cursor))
    or data.runId or data.eventId or ('t' .. os.time() .. '-' .. settle_seq)
  if thread.settled_run == marker then return end

  M.read(id, function(res, err)
    if err then
      -- Do not commit the dedupe marker: a replay from the same cursor must be
      -- able to retry a transient read failure.
      if thread.reconciling then
        local ok, Merge = pcall(require, 't3courier.merge')
        if ok and Merge.abort then pcall(Merge.abort, thread) end
      end
      Notify.error(('Could not read %s: %s'):format(thread.title, err))
      return
    end
    thread.settled_run = marker
    local outcome = data.outcome or 'completed'
    thread.status = outcome == 'completed' and 'done' or 'settled'
    thread.reply = M.reply_text(res)

    local function finish(changed)
      State.set_thread(id, thread, root)

      local Highlights = safe_require('t3courier.highlights')
      if Highlights then pcall(Highlights.update, id, thread.status, root) end

      if changed then
        Notify.changes(('%s finished — files changed · <leader>ta'):format(thread.title))
      else
        Notify.done(('%s finished'):format(thread.title))
      end
      local overlap = false
      for _, path in ipairs(thread.agent_files or {}) do
        if vim.tbl_contains(thread.user_files or {}, path) then overlap = true end
      end
      if overlap then Notify.overlap('agent changes overlap your edits · <leader>tr') end

      if handlers.on_settled then
        local ok, handler_err = pcall(handlers.on_settled, thread, res)
        if not ok then Notify.error('Settle handler failed: ' .. tostring(handler_err)) end
      end
    end

    local Merge = safe_require('t3courier.merge')
    if not Merge then finish(false) return end
    local ok, collect_err = pcall(Merge.collect, thread, function(files)
      thread.agent_files = files
      finish(#files > 0)
    end)
    if not ok then
      Notify.error('Could not collect agent files: ' .. tostring(collect_err))
      finish(false)
    end
  end)
end

return M
