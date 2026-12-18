local MCP = require('t3courier.mcp')
local State = require('t3courier.state')
local Notify = require('t3courier.notify')
local Util = require('t3courier.util')
local Patch = require('t3courier.patch')

local M = {}

local handlers = {}
local settle_seq = 0
local settle_inflight = {}
local write_inflight = {}

local function gen_guard(fn, on_stale)
  local gen = MCP.credential_generation()
  return function(...)
    if gen ~= MCP.credential_generation() or MCP.stopped() then
      if on_stale then on_stale() end
      return
    end
    fn(...)
  end
end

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
  MCP.subscribe('thread.run_settled', M.on_settled)
  MCP.subscribe('thread.needs_input', M.on_input)
end

function M.title(prompt)
  local line = prompt:match '([^\n]+)' or 'T3 task'
  line = vim.trim(line):gsub('^[#%s]+', '')
  return (#line > 60) and (line:sub(1, 57) .. '...') or (line ~= '' and line or 'T3 task')
end

function M.launch(mode, prompt, refs, root, cb, saved_files)
  root = root or Util.root() or vim.fn.getcwd()
  if mode == 'readonly' then
    local Lead = require('t3courier.lead')
    local Save = require('t3courier.save')
    pcall(Save.all, root)
    Lead.send(root, prompt, refs, { legacy = true, cb = function(comp)
      if cb then cb(comp and comp.id) end
    end })
    return
  end
  local Save = require('t3courier.save')
  local user_files = {}
  for _, path in ipairs(saved_files or Save.all(root)) do
    user_files[#user_files + 1] = Util.relpath(path, root)
  end
  local args = { title = M.title(prompt), message = prompt }
  args.workspaceStrategy = { type = 'worktree', baseRef = 'HEAD' }

  local write_id = 'w' .. tostring(os.time()) .. string.format('%x', math.random(1, 0xffffff))
  local write_marker = 't3courier-write:' .. write_id

  local function launch(patch)
    args.title = args.title .. ' · ' .. write_marker
    args.message = write_marker .. '\n' .. (args.message or prompt)
    args.clientRequestId = 't3courier-write-' .. write_id
    local pending = {
      id = write_id, marker = write_marker, args = vim.deepcopy(args), root = root,
      project_id = args.projectId, client_request_id = args.clientRequestId,
      status = 'pending', owner = vim.fn.getpid(), epoch = os.time(),
      lease = os.time(), deadline = os.time() + 120,
      user_files = user_files, refs = refs or {},
    }
    State.set_pending_write(write_id, pending)
    write_inflight[write_id] = true
    MCP.tool('t3_thread_launch', args, gen_guard(function(res, err)
    if err then
      State.transaction(function(d)
        local record = d.pending_writes[write_id]
        if record then record.status = 'outcome_unknown' record.reason = tostring(err) end
      end)
      write_inflight[write_id] = nil
      Notify.report('Write task outcome unknown — reconciling in background: ' .. err)
      if cb then cb(nil) end
      M.reconcile_write(write_id)
      return
    end
    local id = field(res, 'threadId') or field(res, 'id')
    if not id then
      State.transaction(function(d)
        local record = d.pending_writes[write_id]
        if record then record.status = 'outcome_unknown' record.reason = 'no thread id' end
      end)
      write_inflight[write_id] = nil
      Notify.report('Write task outcome unknown — reconciling in background')
      if cb then cb(nil) end
      M.reconcile_write(write_id)
      return
    end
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
    if State.thread(id, root) then
      State.patch_thread(id, root, thread)
    else
      State.set_thread(id, thread, root)
    end
    local Highlights = safe_require('t3courier.highlights')
    if Highlights then pcall(Highlights.attach, id, refs or {}, root) end

    local function ready()
      write_inflight[write_id] = nil
      State.remove_pending_write(write_id)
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
            State.patch_thread(id, root, { worktree = thread.worktree, branch = thread.branch })
            after_worktree()
          elseif attempts < 12 then
            vim.defer_fn(list_worktree, 500)
          else
            State.transaction(function(d)
              local record = d.pending_writes[write_id]
              if record then record.status = 'outcome_unknown' record.reason = 'worktree not ready' end
            end)
            write_inflight[write_id] = nil
            Notify.report('Write task outcome unknown — reconciling in background')
            if cb then cb(nil) end
            M.reconcile_write(write_id)
          end
        end)
      end
      list_worktree()
    else
      ready()
    end
    end, function()
      write_inflight[write_id] = nil
      State.transaction(function(d)
        local record = d.pending_writes[write_id]
        if record then record.status = 'outcome_unknown' record.reason = 'credentials changed' end
      end)
      if cb then cb(nil, 'credentials changed') end
      M.reconcile_write(write_id)
    end))
  end

  local function with_project()
    if mode == 'write' then
      Patch.commit(root, function(sha)
        if not sha then
          Notify.error('Could not snapshot local changes — write task not launched')
          if cb then cb(nil) end
          return
        end
        args.workspaceStrategy.baseRef = sha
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
    local Lead = require('t3courier.lead')
    Lead.resolve_model(root, function(model)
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
  State.patch_thread(id, root, { status = 'input' })
  thread.status = 'input'
  Notify.input(('%s is waiting for your input · <leader>ta'):format(thread.title))
  local Highlights = safe_require('t3courier.highlights')
  if Highlights then pcall(Highlights.update, id, 'input', root) end
end

local function scan_write_marker(mark, cb)
  MCP.environment_id(function(env)
    local args = { allProjects = true, limit = 100 }
    if env then args.environmentId = env end
    MCP.tool('t3_thread_list', args, function(res, err)
      if err then cb(nil, err) return end
      local threads = res and res.threads or {}
      if #threads == 0 then cb(nil) return end
      local answered, completed = false, 0
      local function finish(result, err)
        if answered then return end
        answered = true
        cb(result, err)
      end
      for _, thread in ipairs(threads) do
        MCP.tool('t3_thread_read', { threadId = thread.threadId, view = 'messages', limit = 100,
          maxCharsPerItem = 20000 },
          function(found, rerr)
            if rerr then finish(nil, rerr) return end
            local hit
            for _, item in ipairs(found and (found.items or found.messages) or {}) do
              local text = item.text or item.content
              if type(text) == 'string' and text:find(mark, 1, true) then
                hit = thread.threadId
                break
              end
            end
            completed = completed + 1
            if hit then finish(hit) return end
            if completed == #threads then finish(nil) end
          end)
      end
    end)
  end)
end

local write_reconciling = {}
local write_waiters = {}

local function release_write_waiters(id, result)
  local waiters = write_waiters[id] or {}
  write_waiters[id] = nil
  for _, waiter in ipairs(waiters) do pcall(waiter, result) end
end

function M.reconcile_write(local_id, cb)
  if MCP.stopped() then
    if cb then cb(nil, 'stopped') end
    release_write_waiters(local_id, nil)
    return
  end
  local pending = State.pending_writes()[local_id]
  if not pending or write_inflight[local_id] then if cb then cb(nil) end return end
  if write_reconciling[local_id] then
    if cb then
      write_waiters[local_id] = write_waiters[local_id] or {}
      table.insert(write_waiters[local_id], cb)
    end
    return
  end
  if pending.status == 'send_failed' or pending.status == 'launch_failed' then
    State.remove_pending_write(local_id)
    if cb then cb(nil) end
    return
  end
  write_reconciling[local_id] = true
  local function fail(reason)
    write_reconciling[local_id] = nil
    State.transaction(function(d)
      local record = d.pending_writes[local_id]
      if record then record.status = 'launch_failed' record.reason = reason end
    end)
    Notify.error('Write launch could not be confirmed: ' .. tostring(reason))
    State.remove_pending_write(local_id)
    if cb then cb(nil) end
    release_write_waiters(local_id, nil)
  end
  local function retry()
    write_reconciling[local_id] = nil
    if MCP.stopped() or (pending.deadline or 0) <= os.time() then
      fail('reconciliation deadline passed')
      return
    end
    vim.defer_fn(function()
      if MCP.stopped() then
        if cb then cb(nil, 'stopped') end
        release_write_waiters(local_id, nil)
      else
        M.reconcile_write(local_id, cb)
      end
    end, 5000)
  end
  scan_write_marker(pending.marker, gen_guard(function(thread_id, err)
    if err then retry() return end -- inconclusive: never a terminal failure
    if not thread_id then
      if (pending.deadline or 0) <= os.time() then fail('thread not found') else retry() end
      return
    end
    local thread = {
      id = thread_id, title = pending.args.title, mode = 'write',
      root = pending.root, user_files = pending.user_files or {},
      refs = pending.refs or {}, prompt = pending.args.message,
      status = 'running', started_at = os.time(),
    }
    local function ready()
      local existing = State.thread(thread_id, pending.root)
      if not existing then
        State.set_thread(thread_id, thread, pending.root)
      else
        State.patch_thread(thread_id, pending.root, {
          worktree = existing.worktree or thread.worktree,
          branch = existing.branch or thread.branch,
        })
        thread.worktree, thread.branch = existing.worktree or thread.worktree, existing.branch or thread.branch
      end
      State.remove_pending_write(local_id)
      write_reconciling[local_id] = nil
      if cb then cb(thread_id) end
      release_write_waiters(local_id, thread_id)
    end
    MCP.tool('t3_worktree_list', { threadId = thread_id }, gen_guard(function(status, status_err)
      local fallback_ref
      if type(status) == 'table' then
        for _, ref in ipairs(status.refs or {}) do
          if type(ref) == 'table' and ref.worktreePath and ref.name and ref.current then
            fallback_ref = fallback_ref or ref
            if ref.name:match('^t3/') then
              thread.worktree, thread.branch = ref.worktreePath, ref.name
              break
            end
          end
        end
      end
      local expired = (pending.deadline or 0) <= os.time()
      if status_err and not expired then retry() return end
      if not thread.worktree and fallback_ref and expired then
        thread.worktree, thread.branch = fallback_ref.worktreePath, fallback_ref.name
      end
      if not thread.worktree and not expired then retry() return end
      if not thread.worktree then
        -- The launch was marker-confirmed; persist it even if worktree info is
        -- unavailable, so the task is not orphaned.
        local existing = State.thread(thread_id, pending.root)
        if not existing then State.set_thread(thread_id, thread, pending.root) end
        State.remove_pending_write(local_id)
        write_reconciling[local_id] = nil
        if cb then cb(thread_id) end
        release_write_waiters(local_id, thread_id)
        return
      end
      local existing = State.thread(thread_id, pending.root)
      if not existing then
        State.set_thread(thread_id, thread, pending.root)
      else
        State.patch_thread(thread_id, pending.root, {
          worktree = existing.worktree or thread.worktree,
          branch = existing.branch or thread.branch,
        })
        thread.worktree, thread.branch = existing.worktree or thread.worktree, existing.branch or thread.branch
      end
      local Merge = safe_require('t3courier.merge')
      if Merge and Merge.capture_base then
        pcall(Merge.capture_base, thread, ready)
      else
        ready()
      end
    end, function()
      write_reconciling[local_id] = nil
      write_inflight[local_id] = nil
      State.transaction(function(d)
        local record = d.pending_writes[local_id]
        if record then record.status = 'outcome_unknown' record.reason = 'credentials changed' end
      end)
      if cb then cb(nil, 'credentials changed') end
      release_write_waiters(local_id, nil)
    end))
  end, function()
    write_reconciling[local_id] = nil
    write_inflight[local_id] = nil
    State.transaction(function(d)
      local record = d.pending_writes[local_id]
      if record then record.status = 'outcome_unknown' record.reason = 'credentials changed' end
    end)
    if cb then cb(nil, 'credentials changed') end
    release_write_waiters(local_id, nil)
  end))
end

-- Re-read running write threads periodically so a transient missed settle
-- event cannot leave them stuck. Readonly compositions are reconciled by Lead.
function M.reconcile(root)
  root = root or Util.root() or vim.fn.getcwd()
  for id, pending in pairs(State.pending_writes()) do
    if pending.status ~= 'launch_failed' and pending.status ~= 'send_failed' then
      M.reconcile_write(id)
    end
  end
  for id, thread in pairs(State.threads(root)) do
    if (thread.status == 'running' or thread.status == 'input') and not State.readonly(id) then
      M.read(id, function(res, err)
        if err or not res then return end
        local status = (res.thread and res.thread.status) or res.status
        local newest_run
        local runs = res.recentRuns or (res.thread and res.thread.recentRuns) or {}
        for _, run in ipairs(runs) do
          if not newest_run or (run.ordinal or 0) >= (newest_run.ordinal or 0) then newest_run = run end
        end
        status = (newest_run and newest_run.status) or status
        if status == 'completed' or status == 'settled' or status == 'failed'
            or status == 'cancelled' or status == 'interrupted' or status == 'rolled_back' then
          M.on_settled({ threadId = id, outcome = status, runId = newest_run and newest_run.runId },
            { eventId = 'reconcile-' .. id .. '-' .. os.time() })
        end
      end)
    end
  end
end

function M.on_settled(data, params)
  local id = data.threadId or data.id
  local thread = State.find_thread(id)
  if not thread then return end
  local root = thread.root
  settle_seq = settle_seq + 1
  local marker = data.runId or (params and (params.eventId or params.cursor))
    or data.eventId or ('t' .. os.time() .. '-' .. settle_seq)
  if type(marker) ~= 'string' and type(marker) ~= 'number' then marker = tostring(marker) end
  if thread.settled_run == marker then return end
  local inflight_key = id .. '|' .. tostring(marker)
  if settle_inflight[inflight_key] then return end
  settle_inflight[inflight_key] = true

  M.read(id, function(res, err)
    if err then
      -- No persistent reservation: a replay or the reconcile timer can retry.
      settle_inflight[inflight_key] = nil
      if thread.reconciling then
        local ok, Merge = pcall(require, 't3courier.merge')
        if ok and Merge.abort then pcall(Merge.abort, thread) end
      end
      Notify.error(('Could not read %s: %s'):format(thread.title, err))
      return
    end
    local outcome = data.outcome or 'completed'
    thread.status = outcome == 'completed' and 'done' or 'settled'
    thread.reply = M.reply_text(res)

    local function finish(changed)
      settle_inflight[inflight_key] = nil
      State.patch_thread(id, root, {
        settled_run = marker, status = thread.status, reply = thread.reply,
        agent_files = thread.agent_files,
      })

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
