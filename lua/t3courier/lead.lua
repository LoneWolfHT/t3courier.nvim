local MCP = require('t3courier.mcp')
local State = require('t3courier.state')
local Notify = require('t3courier.notify')
local Util = require('t3courier.util')

local M = {}

local READ_ONLY = table.concat({
  'You are operating read-only for t3courier tasks.',
  'Read and answer only; do not edit files, run mutating commands, or start threads.',
  'You may message task threads with queued advice, but never steer or interrupt their work.',
}, ' ')

local RECOVERY_WINDOW = 120 -- seconds; bounded marker recovery window
local buffered = {} -- runId/requestId -> event, only for the current process
local settling_live = {} -- in-process settles; persisted 'settling' is stale
local creating = {} -- project id -> true, single-flight
local creating_waiters = {} -- project id -> queued callbacks
local active_callers = {} -- project id -> current Lead.ensure caller
local creating_token = {} -- project id -> attempt id
local settle_inflight_lead = {}
local scanning = {}
local input_resolving = {}
local reconcile_run
local reconcile_marker

local function stale(gen)
  return gen ~= nil and gen ~= MCP.credential_generation()
end

local function stale_create(project_id, attempt)
  return function()
    if creating_token[project_id] ~= attempt then return end
    creating[project_id] = nil
    creating_token[project_id] = nil
    local cb = active_callers[project_id]
    active_callers[project_id] = nil
    if cb then pcall(cb, nil, 'credentials changed') end
    local waiters = creating_waiters[project_id] or {}
    creating_waiters[project_id] = nil
    for _, waiter in ipairs(waiters) do pcall(waiter, nil, 'credentials changed') end
  end
end

local function guarded(gen, fn, on_stale)
  return function(...)
    if stale(gen) then
      if on_stale then on_stale() end
      return
    end
    fn(...)
  end
end

local function fenced(fn)
  return guarded(MCP.credential_generation(), fn)
end

local function release_create(project_id, cb, lead, err)
  creating[project_id] = nil
  active_callers[project_id] = nil
  creating_token[project_id] = nil
  local waiters = creating_waiters[project_id] or {}
  creating_waiters[project_id] = nil
  if cb then cb(lead, err) end
  for _, waiter in ipairs(waiters) do waiter(lead, err) end
end

local function marker(prefix, id)
  return ('t3courier-%s:%s'):format(prefix, id)
end

local function new_id()
  local bytes = vim.uv.random(8)
  return (bytes:gsub('.', function(c) return string.format('%02x', string.byte(c)) end))
end

local function title(prompt)
  local line = vim.trim(tostring(prompt or ''):match '([^\n]+)' or 'Read-only task')
  return #line > 60 and (line:sub(1, 57) .. '...') or line
end

local function instruction_for(lead)
  return lead.instructed and '' or READ_ONLY
end

local function claim_create(project_id, cb)
  creating[project_id] = true
  active_callers[project_id] = cb
  creating_token[project_id] = new_id()
  return creating_token[project_id]
end

local function owner()
  return vim.fn.getpid()
end

local function highlights(fn, ...)
  local ok, module = pcall(require, 't3courier.highlights')
  if not ok or not module then return end
  local call = module[fn]
  if call then pcall(call, ...) end
end

local function compose_message(parts)
  return table.concat(parts, '\n')
end

local function ref_text(refs, root)
  local out = {}
  for _, ref in ipairs(refs or {}) do
    local path = ref.path or ''
    local full = path ~= '' and Util.abspath(path, root) or nil
    local lines
    if full and vim.api.nvim_buf_is_valid(ref.bufnr) then
      lines = vim.api.nvim_buf_get_lines(ref.bufnr, math.max(0, (ref.s or 1) - 1),
        ref.e or (ref.s or 1), false)
    elseif full then
      local data = Util.read_file(full)
      lines = data and vim.split(data, '\n', { plain = true }) or nil
    end
    if lines then
      out[#out + 1] = ('[%s]\n%s'):format(path, table.concat(lines, '\n'))
    else
      return nil, 'unreadable reference: ' .. path
    end
  end
  return table.concat(out, '\n\n')
end

local function is_assistant(message)
  if type(message) ~= 'table' then return false end
  local role = message.role or (message.author and message.author.role)
  return role == 'assistant' or role == 'agent' or message.type == 'assistant_message'
end

local function messages_of(res)
  if type(res) ~= 'table' then return {} end
  return res.messages or (res.thread and res.thread.messages) or res.items or {}
end

local function last_assistant(res, run_id, allow_fallback)
  local messages = messages_of(res)
  local fallback
  for i = #messages, 1, -1 do
    local message = messages[i]
    if is_assistant(message) then
      local text = message.text or message.content or (message.message and message.message.text)
      if type(text) == 'string' and text ~= '' then
        fallback = fallback or text
        if run_id and message.runId == run_id then return text end
      end
    end
  end
  return allow_fallback and fallback or nil
end

local function run_terminal(res, run_id, allow_fallback)
  if allow_fallback or not run_id then return true end
  local runs = res and (res.recentRuns or (res.thread and res.thread.recentRuns)) or {}
  for _, run in ipairs(runs) do
    if run.runId == run_id then
      return run.status == 'completed' or run.status == 'settled'
        or run.status == 'failed' or run.status == 'cancelled' or run.status == 'interrupted'
        or run.status == 'rolled_back'
    end
  end
  return false
end

local function set_comp(id, changes)
  State.patch_readonly(id, changes)
  return State.readonly(id)
end

local function set_comp_if(id, allowed, changes)
  return State.patch_readonly_if(id, allowed, changes)
end

local function apply_reply(id, reply)
  settling_live[id] = nil
  local comp = State.readonly(id)
  if not comp or comp.superseded_by then return end
  if not set_comp_if(id, { 'running', 'settling', 'sending', 'outcome_unknown', 'input' },
      { status = 'settled', reply = reply, reason = State.UNSET }) then return end
  if State.thread(id, comp.root) then
    State.patch_thread(id, comp.root, { status = 'done', reply = reply })
  end
  if comp.parent then
    State.patch_readonly(comp.parent, { status = 'settled', superseded_by = id })
    local parent = State.readonly(comp.parent)
    if parent and State.thread(comp.parent, parent.root) then
      State.patch_thread(comp.parent, parent.root, { status = 'settled' })
    end
  end
  highlights('update', id, 'done', comp.root)
  Notify.done(('%s finished'):format(comp.title or 'Read-only task'))
end

local settle_attempts = {}

local function settle_comp(id)
  local comp = State.readonly(id)
  if not comp or comp.status == 'settled' or comp.status == 'settling' or comp.superseded_by then return end
  if not set_comp_if(id, { 'running', 'sending', 'outcome_unknown', 'settle_unknown', 'input' },
      { status = 'settling' }) then return end
  settling_live[id] = true
  local args = { view = 'messages', limit = 100, maxCharsPerItem = 20000 }
  local function fail(err)
    settling_live[id] = nil
    settle_attempts[id] = nil
    if State.readonly(id) and State.readonly(id).superseded_by then return end
    if not set_comp_if(id, { 'settling', 'running' },
        { status = 'settle_unknown', reason = tostring(err) }) then return end
    local comp = State.readonly(id)
    if comp and State.thread(id, comp.root) then
      State.patch_thread(id, comp.root, { status = 'settle_unknown' })
    end
    Notify.error(('Could not read lead answer: %s'):format(err))
  end
  local function retry(err)
    settling_live[id] = nil
    if State.readonly(id) and State.readonly(id).superseded_by then return end
    if not set_comp_if(id, { 'settling' }, { status = 'running' }) then return end
    settle_attempts[id] = (settle_attempts[id] or 0) + 1
    if settle_attempts[id] > 30 then fail(err or 'reply not available') return end
    vim.defer_fn(function() if not MCP.stopped() then settle_comp(id) end end, 1000)
  end
  local function read_lead()
    local a = vim.deepcopy(args)
    a.threadId = comp.thread_id
    MCP.tool('t3_thread_read', a, fenced(function(res, err)
      if not err and not run_terminal(res, comp.run_id, false) then retry('run not terminal') return end
      local reply = err and nil or last_assistant(res, comp.run_id, false)
      if reply then settle_attempts[id] = nil apply_reply(id, reply) return end
      retry(err or 'no assistant reply for this run')
    end))
  end
  read_lead()
end

local function reconcile_event(data)
  local run_id = data.runId
  for id, comp in pairs(State.readonly_records()) do
    -- Legacy callers and fake servers may settle by local composition id.
    if (run_id and comp.run_id == run_id or (not run_id and data.threadId == id))
        and comp.status ~= 'settled' then
      settle_comp(id)
      return true
    end
  end
  if run_id then buffered[run_id] = { kind = 'run_settled', at = os.time() } end
  return false
end

function M.on_settled(data)
  if type(data) ~= 'table' then return end
  reconcile_event(data)
end

local function prune_buffer()
  local count = 0
  local now = os.time()
  for key, entry in pairs(buffered) do
    count = count + 1
    if now - (entry.at or 0) > 300 then buffered[key] = nil end
  end
  if count > 100 then
    for key, entry in pairs(buffered) do
      if entry.kind == 'run_settled' then buffered[key] = nil end
    end
  end
end

local function resolve_input(key, attempts)
  local gen = MCP.credential_generation()
  if input_resolving[key] then return end
  local record = State.transaction(function(d) return d.inputs[key] end)
  if not record then return end
  input_resolving[key] = true
  MCP.environment_id(function(env)
    local args = { action = 'read', requestId = record.requestId }
    if env then args.environmentId = env end
    MCP.tool('t3_pending_request', args, guarded(gen, function(res, err)
      if err then
        if attempts < 5 then
          input_resolving[key] = nil
          vim.defer_fn(function()
            if not MCP.stopped() then resolve_input(key, attempts + 1) end
          end, 2000)
        else
          State.transaction(function(d)
            if d.inputs[key] then d.inputs[key].failed_at = os.time() end
          end)
          input_resolving[key] = nil
          Notify.input('A lead task needs input but its request could not be attributed yet · <leader>ta')
        end
        return
      end
      local run = res and (res.runId or (res.request and res.request.runId))
      if run then
        for id, comp in pairs(State.readonly_records()) do
          if comp.run_id == run and (comp.status == 'settled' or comp.superseded_by) then
            State.transaction(function(d) d.inputs[key] = nil end)
            input_resolving[key] = nil
            buffered[key] = nil
            return
          end
          if comp.run_id == run and comp.status ~= 'settled' and not comp.superseded_by then
            if not set_comp_if(id, { 'running', 'sending', 'input', 'settling',
                'outcome_unknown', 'settle_unknown' }, { status = 'input' }) then
              input_resolving[key] = nil
              return -- keep the record for another reconciliation tick
            end
            State.patch_thread(id, comp.root, { status = 'input' })
            Notify.input(('%s needs input · <leader>ta'):format(comp.title or 'Read-only task'))
            State.transaction(function(d) d.inputs[key] = nil end)
              input_resolving[key] = nil
            buffered[key] = nil
            return
          end
        end
      end
      if attempts < 5 then
        input_resolving[key] = nil
        vim.defer_fn(function()
          if not MCP.stopped() then resolve_input(key, attempts + 1) end
        end, 2000)
      else
        -- Keep the record so reconciliation can retry after a restart; do not
        -- silently discard a blocked input.
        State.transaction(function(d)
          local record = d.inputs[key]
          if record then record.failed_at = os.time() end
        end)
        input_resolving[key] = nil
        Notify.input('A lead task needs input but its request could not be attributed yet · <leader>ta')
      end
    end, function() input_resolving[key] = nil end))
  end)
end

function M.on_input(data)
  if type(data) ~= 'table' then return end
  local is_lead = false
  for _, lead in pairs(State.leads()) do
    if lead.id == data.threadId then is_lead = true break end
  end
  if not is_lead then return end -- write-task input belongs to Threads.on_input
  local key = tostring(data.threadId or '') .. '|' .. tostring(data.requestId or data.request_id or '')
  if not data.requestId and not data.request_id then return end
  local record = {
    threadId = data.threadId, requestId = data.requestId or data.request_id,
    kind = data.kind, at = os.time(),
  }
  local added = State.transaction(function(d)
    if d.inputs[key] then return false end
    d.inputs[key] = record
    return true
  end)
  if not added then return end -- duplicate event
  buffered['input:' .. key] = { kind = 'needs_input', at = os.time() }
  prune_buffer()
  Notify.input('lead thread needs input · <leader>ta')
  vim.defer_fn(function() resolve_input(key, 0) end, 100)
end

local reconcile_timer

function M.setup()
  MCP.subscribe('thread.run_settled', M.on_settled)
  MCP.subscribe('thread.needs_input', M.on_input)
  MCP._on_active = function()
    if not MCP.stopped() then pcall(M.reconcile) end
  end
  if not reconcile_timer then
    reconcile_timer = vim.uv.new_timer()
    reconcile_timer:start(30000, 30000, vim.schedule_wrap(function()
      if MCP.configured() and not MCP.stopped() then pcall(M.reconcile) end
    end))
  end
end

local function validate(project_id, lead, cb)
  if not lead or not lead.id then cb(nil, 'no lead id') return end
  MCP.tool('t3_thread_read', { threadId = lead.id }, function(res, err)
    if err and tostring(err):find('thread_not_found', 1, true) then
      cb(nil, nil) -- absent: callers clear conditionally
      return
    end
    if err then cb(nil, err) return end -- transient: do not recreate
    local actual = (res and (res.thread or res)) or {}
    cb({
      id = lead.id, link = lead.link, project_id = lead.project_id,
      runtimeMode = actual.runtimeMode or lead.runtimeMode,
      interactionMode = actual.interactionMode or lead.interactionMode,
      instructed = lead.instructed,
    })
  end)
end

local function scan_marker(project_id, mark, cb, cursor, pages)
  pages = pages or 0
  MCP.environment_id(function(env)
    local args = { limit = 100 }
    if project_id then args.projectId = project_id end
    if env then args.environmentId = env end
    if cursor then args.cursor = cursor end
    MCP.tool('t3_thread_list', args, function(res, err)
      if err then cb(nil, err) return end
      local threads = res and res.threads or {}
      if #threads == 0 then
        cb(nil)
        return
      end
      local completed, answered = 0, false
      local function finish(found, err)
        if answered then return end
        answered = true
        cb(found, err)
      end
      for _, thread in ipairs(threads) do
        MCP.tool('t3_thread_read', { threadId = thread.threadId, view = 'messages', limit = 100 },
          function(found, rerr)
            if rerr then finish(nil, rerr) return end
            local hit
            if not rerr then
              for _, item in ipairs(messages_of(found)) do
                local text = item.text or item.content
                if (item.type == 'user_message' or item.role == 'user')
                  and type(text) == 'string' and text:find(mark, 1, true) then
                  hit = {
                    threadId = thread.threadId,
                    link = thread.link or (found.thread and found.thread.link),
                    runId = item.runId,
                  }
                  break
                end
              end
            end
            completed = completed + 1
            if hit then finish(hit) return end
            if completed == #threads and not answered then
              if res.nextCursor and pages < 10 then
                scan_marker(project_id, mark, cb, res.nextCursor, pages + 1)
              else
                finish(nil)
              end
            end
          end)
      end
    end)
  end)
end

local function create(project_id, root, model, cb, gen)
  if creating[project_id] then
    creating_waiters[project_id] = creating_waiters[project_id] or {}
    table.insert(creating_waiters[project_id], cb)
    return
  end
  local pending = State.lead(project_id)
  if pending and pending.id then
    local attempt = claim_create(project_id, cb)
    validate(project_id, pending, guarded(gen, function(lead, err)
      release_create(project_id, cb, lead, err)
    end, stale_create(project_id, attempt)))
    return
  end
  if pending and pending.marker then
    local attempt = claim_create(project_id, cb)
    scan_marker(project_id, pending.marker, guarded(gen, function(found, serr)
      if found then
        State.patch_lead(project_id, {
          id = found.threadId, link = found.link, status = 'ready', reason = State.UNSET,
        })
        release_create(project_id, cb, State.lead(project_id))
      elseif serr then
        release_create(project_id, cb, nil, serr) -- inconclusive: never relaunch
      elseif (pending.deadline or 0) > os.time() then
        release_create(project_id, cb, nil, 'lead launch outcome unknown; reconciling')
      else
        State.patch_lead(project_id, { marker = State.UNSET, client_request_id = State.UNSET })
        creating[project_id] = nil
        create(project_id, root, model, cb, gen)
      end
    end, stale_create(project_id, attempt)))
    return
  end
  local attempt = claim_create(project_id, cb)
  local id = new_id()
  local request_id = 't3courier-lead-' .. id
  local mark = marker('lead', id)
  local record = {
    status = 'pending',
    runtimeMode = 'full-access', interactionMode = 'default',
    instructed = true, -- creation message already contains the read-only instruction
    project_id = project_id, root = root, client_request_id = pending and pending.client_request_id or request_id,
    marker = pending and pending.marker or mark, owner = owner(), epoch = os.time(),
    lease = os.time(), deadline = os.time() + RECOVERY_WINDOW,
  }
  State.set_lead(project_id, record)
  local args = {
    title = 'T3 Courier Lead · ' .. record.marker,
    message = record.marker .. '\n' .. READ_ONLY,
    projectId = project_id,
    workspaceStrategy = { type = 'root' },
    interactionMode = 'default',
    runtimeMode = 'full-access',
    clientRequestId = record.client_request_id,
  }
  if model then args.modelSelection = model end
  MCP.tool('t3_thread_launch', args, guarded(gen, function(res, err)
    if err then
      State.patch_lead(project_id, { status = 'outcome_unknown', reason = tostring(err) })
      release_create(project_id, cb, nil, err)
      return
    end
    local thread_id = res and (res.threadId or res.id)
    if not thread_id then
      State.patch_lead(project_id, { status = 'outcome_unknown', reason = 'no thread id' })
      release_create(project_id, cb, nil, 'lead launch returned no thread id')
      return
    end
    State.patch_lead(project_id, {
      id = thread_id, link = res.link, status = 'ready', reason = State.UNSET,
    })
    release_create(project_id, cb, State.lead(project_id))
  end, stale_create(project_id, attempt)))
end

function M.ensure(root, cb)
  local gen = MCP.credential_generation()
  MCP.ensure_project(root, guarded(gen, function(project_id, err)
    if not project_id then cb(nil, err or 'project lookup failed') return end
    M.resolve_model(root, guarded(gen, function(model)
      local lead = State.lead(project_id)
      if creating[project_id] then
        create(project_id, root, model, cb, gen) -- queues behind the in-flight create
        return
      end
      if lead and lead.id then
        local stored_mode = lead.runtimeMode
        local attempt = claim_create(project_id, cb)
        validate(project_id, lead, guarded(gen, function(found, verr)
          if found and found.runtimeMode == 'full-access' then
            if stored_mode ~= found.runtimeMode then
              State.patch_lead(project_id, {
                runtimeMode = found.runtimeMode, interactionMode = found.interactionMode,
              })
            end
            release_create(project_id, cb, found)
          elseif found then
            if State.clear_lead_if(project_id, found.id, stored_mode) then
              creating[project_id] = nil
              create(project_id, root, model, cb, gen)
            else
              release_create(project_id, cb, nil, 'lead state changed')
            end
          elseif verr then
            release_create(project_id, cb, nil, verr)
          elseif State.clear_lead_if(project_id, lead.id, lead.runtimeMode) then
            creating[project_id] = nil
            create(project_id, root, model, cb, gen)
          else
            release_create(project_id, cb, nil, 'lead state changed')
          end
        end, stale_create(project_id, attempt)))
      else
        create(project_id, root, model, cb, gen)
      end
    end, function() cb(nil, 'credentials changed') end))
  end, function() cb(nil, 'credentials changed') end))
end

function M.send(root, prompt, refs, opts)
  opts = opts or {}
  local gen = MCP.credential_generation()
  local active_comp
  local function failed(err, terminal)
    if active_comp and not terminal then
      set_comp_if(active_comp, { 'pending', 'sending' },
        { status = 'outcome_unknown', reason = tostring(err) })
    end
    local text = tostring(err)
    if terminal then
      Notify.error('Read-only task failed: ' .. text)
    else
      Notify.report('Read-only task outcome unknown — reconciling in background')
    end
    if opts.cb then opts.cb(nil, err) end
  end
  M.ensure(root, guarded(gen, function(lead, err)
    if not lead then failed(err, true) return end
    local text, rerr = ref_text(refs, root)
    if rerr then failed(rerr, true) return end
    local id = 'c' .. new_id()
    active_comp = id
    local comp = {
      id = id, thread_id = lead.id, title = title(prompt), mode = 'readonly',
      status = 'pending', prompt = prompt, refs = refs or {},
      project_id = lead.project_id,
      marker = marker('composition', id), parent = opts.parent, legacy = opts.legacy == true,
      owner = owner(), epoch = os.time(), lease = os.time(),
      deadline = os.time() + RECOVERY_WINDOW, root = root,
    }
    local _, saved = State.set_readonly(id, comp)
    if not saved then failed('could not persist composition', true) return end
    local _, thread_saved = State.set_thread(id, {
      id = id, title = comp.title, mode = 'readonly', root = root,
      status = 'running', started_at = os.time(), user_files = {}, refs = refs or {},
      thread_id = lead.id, link = lead.link,
    }, root)
    if not thread_saved then
      State.patch_readonly(id, { status = 'send_failed', reason = 'could not persist composition thread' })
      failed('could not persist composition thread', true)
      return
    end
    highlights('attach', id, refs or {}, root)
    local body = { comp.marker, instruction_for(lead), prompt }
    if text and text ~= '' then body[#body + 1] = text end
    State.patch_readonly(id, { status = 'sending' })
    MCP.tool('t3_thread_send', {
      threadId = lead.id, message = compose_message(body), mode = 'queue',
    }, guarded(gen, function(res, serr)
      local reason, terminal
      if serr then reason = tostring(serr)
      elseif not res or not res.runId or res.runId == '' then reason = 'no run id'
      elseif res.delivery == 'steered' or res.delivery == 'restarted' then
        reason, terminal = 'send was ' .. tostring(res.delivery), true
      else
        for other, record in pairs(State.readonly_records()) do
          if other ~= id and record.run_id == res.runId then
            reason, terminal = 'run id reused', true
            break
          end
        end
      end
      if reason then
        local final = 'outcome_unknown' -- remain reconcilable even for rejected delivery
        if set_comp_if(id, { 'sending', 'pending' }, { status = final, reason = reason }) then
          State.patch_thread(id, root, { status = final, reason = reason })
        end
        failed(reason, terminal)
        if not MCP.stopped() then reconcile_marker(id) end
        return
      end
      State.patch_lead(lead.project_id, { instructed = true })
      if not set_comp_if(id, { 'sending', 'pending' }, { run_id = res.runId, status = 'running' }) then
        -- A later state won; still release the composer with the current record.
        if opts.cb then opts.cb(State.readonly(id)) end
        return
      end
      local event = buffered[res.runId]
      if event then
        buffered[res.runId] = nil
        if event.kind == 'run_settled' then settle_comp(id) end
      elseif not MCP.stopped() then
        reconcile_run(id, State.readonly(id)) -- authoritative read, no event needed
      end
      if opts.cb then opts.cb(State.readonly(id)) end
    end, function() failed('credentials changed') end))
  end, function() failed('credentials changed') end))
end

function M.reply(root, id, prompt, refs, cb)
  local parent = State.readonly(id)
  if not parent or parent.superseded_by then
    Notify.error('No read-only task to reply to')
    if cb then cb(nil, 'no composition to reply to') end
    return
  end
  M.send(root, prompt, refs or parent.refs or {}, { parent = id, cb = function(comp, err)
    if comp then
      State.patch_readonly(id, { status = 'settled', superseded_by = comp.id })
      State.patch_thread(id, (State.readonly(id) or parent).root, { status = 'settled' })
    end
    if cb then cb(comp, err) end
  end })
end

function M.invalidate()
  local waiters = creating_waiters
  local callers = active_callers
  creating, creating_waiters, active_callers, creating_token = {}, {}, {}, {}
  for _, caller in pairs(callers or {}) do pcall(caller, nil, 'credentials changed') end
  settling_live, scanning, settle_inflight_lead, input_resolving = {}, {}, {}, {}
  for _, list in pairs(waiters or {}) do
    for _, waiter in ipairs(list) do pcall(waiter, nil, 'credentials changed') end
  end
  State.transaction(function(d) d.leads = {} end)
end

function M.resolve_model(root, cb)
  MCP.find_project(root, function(project_id)
    local function fallback() MCP.default_model(cb) end
    if not project_id then fallback() return end
    MCP.environment_id(function(env)
      local args = { projectId = project_id }
      if env then args.environmentId = env end
      MCP.tool('t3_project_read', args, function(project, err)
        local selection = not err and project and (project.defaultModelSelection or
          (project.project and project.project.defaultModelSelection))
        if type(selection) ~= 'table' or not selection.model then fallback() return end
        local instance = selection.instanceId or selection.providerInstanceId or selection.provider
        cb({ instanceId = instance, model = selection.model })
      end)
    end)
  end)
end

function M.model_label(root, cb)
  M.resolve_model(root, function(model)
    local name = model and tostring(model.model or '') or ''
    local instance = model and tostring(model.instanceId or '') or ''
    local label = name:find('/', 1, true) and name
      or ((instance ~= '' and name ~= '') and (instance .. '/' .. name) or name)
    cb(label ~= '' and label or nil)
  end)
end

function M.status(root)
  MCP.find_project(root, function(project_id)
    local lead = project_id and State.lead(project_id)
    if not lead then Notify.report('No T3 Courier lead for this project — run :T3CourierLead') return end
    if not lead.id then Notify.report('T3 Courier lead is pending confirmation') return end
    MCP.tool('t3_thread_read', { threadId = lead.id }, function(_, err)
      if err then Notify.report('T3 Courier lead is unavailable — run :T3CourierLead')
      else Notify.report(('lead · %s'):format(tostring(lead.link or lead.id))) end
    end)
  end)
end

reconcile_marker = function(id)
  local comp = State.readonly(id)
  if not comp or comp.run_id or comp.status == 'send_failed' or scanning[id] then return end
  scanning[id] = true
  scan_marker(comp.project_id, comp.marker, fenced(function(found, serr)
    scanning[id] = nil
    local current = State.readonly(id)
    if not current or current.run_id then return end
    if serr then
      if (comp.deadline or 0) > os.time() then
        vim.defer_fn(function()
          if not MCP.stopped() then reconcile_marker(id) end
        end, 5000)
      else
        if set_comp_if(id, { 'pending', 'sending', 'outcome_unknown', 'settle_unknown' },
            { status = 'outcome_unknown', reason = 'marker scan failed: ' .. tostring(serr) }) then
          State.patch_thread(id, comp.root, { status = 'outcome_unknown' })
        end
      end
      return -- never mark send_failed on an inconclusive scan
    end
    if found then
      if found.runId then
        for other, record in pairs(State.readonly_records()) do
          if other ~= id and record.run_id == found.runId then return end
        end
        if set_comp_if(id, { 'pending', 'sending', 'running', 'outcome_unknown', 'settle_unknown' },
            { run_id = found.runId, status = 'running', reason = State.UNSET }) then
          State.patch_thread(id, comp.root, { status = 'running', reason = State.UNSET })
          reconcile_run(id, State.readonly(id))
        end
      else
        if (comp.deadline or 0) <= os.time() then
          if set_comp_if(id, { 'pending', 'sending', 'outcome_unknown', 'settle_unknown' },
              { status = 'send_failed', reason = 'message found without run id' }) then
            State.patch_thread(id, comp.root, { status = 'send_failed' })
            Notify.error('Read-only task reply could not be resolved')
          end
        else
          vim.defer_fn(function()
            if not MCP.stopped() then reconcile_marker(id) end
          end, 5000)
        end
      end
      return
    end
    if (comp.deadline or 0) <= os.time() then
      if set_comp_if(id, { 'pending', 'sending', 'outcome_unknown', 'settle_unknown' },
          { status = 'send_failed', reason = 'marker not found before deadline' }) then
        State.patch_thread(id, comp.root, { status = 'send_failed' })
        Notify.error('Read-only task send could not be confirmed')
      end
    end
  end))
end

reconcile_run = function(id, comp)
  MCP.tool('t3_thread_read', { threadId = comp.thread_id, view = 'activity', limit = 100 },
    fenced(function(res, err)
      local runs = res and (res.recentRuns or (res.thread and res.thread.recentRuns)) or {}
      for _, run in ipairs(runs) do
        if run.runId == comp.run_id then
          local status = run.status
          if status == 'completed' or status == 'settled' or status == 'failed'
              or status == 'cancelled' or status == 'interrupted' or status == 'rolled_back' then
            settle_comp(id)
          end
          return -- still active: leave it running, the event or next tick will settle it
        end
      end
      if (comp.deadline or 0) <= os.time() then
        if set_comp_if(id, { 'running', 'outcome_unknown', 'settle_unknown' },
            { status = 'settle_unknown', reason = tostring(err or 'run not found') }) then
          State.patch_thread(id, comp.root, { status = 'settle_unknown' })
          Notify.error('Could not confirm read-only task result')
        end
      end
    end))
end

local function validate_stored_lead(project_id, lead)
  local gen = MCP.credential_generation()
  MCP.tool('t3_thread_read', { threadId = lead.id }, guarded(gen, function(_, err)
    if err and tostring(err):find('thread_not_found', 1, true) then
      State.clear_lead_if(project_id, lead.id, lead.runtimeMode)
    end
  end))
end

local function reconcile_pending_lead(project_id, lead)
  local key = 'lead:' .. project_id
  if lead.id or not lead.marker or creating[project_id] or scanning[key] then return end
  scanning[key] = true
  scan_marker(project_id, lead.marker, fenced(function(found, err)
    scanning[key] = nil
    if err then return end -- inconclusive: keep the record for another tick
    local current = State.lead(project_id)
    if not current or current.marker ~= lead.marker then return end
    if found then
      State.patch_lead(project_id, {
        id = found.threadId, link = found.link, status = 'ready', reason = State.UNSET,
      })
    elseif (lead.deadline or 0) <= os.time() then
      if State.clear_lead_if(project_id, nil, lead.runtimeMode) then
        Notify.error('T3 Courier lead could not be confirmed')
      end
    end
  end))
end

function M.reconcile()
  for project_id, lead in pairs(State.leads()) do
    if lead.id then validate_stored_lead(project_id, lead)
    else reconcile_pending_lead(project_id, lead) end
  end
  for id, comp in pairs(State.readonly_records()) do
    if comp.status == 'settled' or comp.status == 'send_failed'
        or comp.status == 'settle_unknown' or comp.superseded_by then
      -- resolved: leave it alone
    elseif settling_live[id] then
      -- a read is already in flight in this process
    elseif comp.status == 'settling' then
      State.patch_readonly(id, { status = 'running' }) -- stale from a restart
      State.patch_thread(id, comp.root, { status = 'running' })
      if comp.run_id then reconcile_run(id, comp) else reconcile_marker(id) end
    elseif comp.run_id then
      reconcile_run(id, comp)
    else
      reconcile_marker(id)
    end
  end
  local retry_inputs = {}
  State.transaction(function(d)
    for key, input in pairs(d.inputs or {}) do
      if not input_resolving[key]
          and (not input.failed_at or (input.failed_at + RECOVERY_WINDOW) <= os.time()) then
        retry_inputs[#retry_inputs + 1] = key
      end
    end
  end)
  for _, key in ipairs(retry_inputs) do resolve_input(key, 0) end
  prune_buffer()
end

return M
