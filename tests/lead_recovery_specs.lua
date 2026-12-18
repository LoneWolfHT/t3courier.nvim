-- Recovery specs for the per-project lead thread.
local root = assert(os.getenv('T3COURIER_TEST_ROOT'), 'T3COURIER_TEST_ROOT is not set')
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path

local function check(cond, msg)
  if not cond then error(msg, 2) end
end

local function wait_for(predicate, ms)
  return vim.wait(ms or 3000, predicate, 20)
end

local Lead = require('t3courier.lead')
local State = require('t3courier.state')
local MCP = require('t3courier.mcp')

local saved = {
  ensure_project = MCP.ensure_project,
  find_project = MCP.find_project,
  environment_id = MCP.environment_id,
  default_model = MCP.default_model,
  tool = MCP.tool,
}

local project_id = 'recovery-project'
local lead_id = 'recovery-lead'
local marker_seen
local send_callback
local visible

local function install_stubs()
  send_callback, marker_seen = nil, nil
  MCP.ensure_project = function(_, cb) cb(project_id) end
  MCP.find_project = function(_, cb) cb(project_id) end
  MCP.environment_id = function(cb) cb(nil) end
  MCP.default_model = function(cb) cb({ instanceId = 'opencode', model = 'test-model' }) end
  MCP.tool = function(name, args, cb)
    if name == 't3_project_read' then
      cb({ defaultModelSelection = { instanceId = 'opencode', model = 'test-model' } })
    elseif name == 't3_thread_read' and not args.view then
      cb({ thread = { status = 'completed' } })
    elseif name == 't3_thread_read' and args.view == 'activity' then
      cb({ recentRuns = { { runId = visible.run_id, status = 'completed', ordinal = 1 } } })
    elseif name == 't3_thread_read' and args.maxCharsPerItem then
      cb({
        items = { { type = 'assistant_message', runId = visible.run_id, text = 'RECOVERED' } },
        recentRuns = { { runId = visible.run_id, status = 'completed', ordinal = 1 } },
      })
    elseif name == 't3_thread_read' then
      cb({ items = { { type = 'user_message', runId = visible.run_id, text = visible.text } } })
    elseif name == 't3_thread_list' then
      cb({ threads = { { threadId = lead_id } }, nextCursor = nil })
    elseif name == 't3_thread_send' then
      marker_seen = args.message:match('t3courier%-composition:[%w]+')
      send_callback = cb
    else
      cb(nil, 'unexpected tool ' .. name)
    end
  end
  State.set_lead(project_id, {
    id = lead_id, link = 'link', project_id = project_id,
    status = 'ready', runtimeMode = 'full-access',
    interactionMode = 'default', instructed = true,
  })
end

local function restore()
  MCP.ensure_project, MCP.find_project, MCP.environment_id = saved.ensure_project, saved.find_project, saved.environment_id
  MCP.default_model, MCP.tool = saved.default_model, saved.tool
end

local function new_visible(run_id)
  visible = { run_id = run_id, text = 'placeholder' }
end

-- 1. Lost send reply: the message reaches T3 but the client sees an error.
install_stubs()
new_visible('run-late')
local comp
Lead.send('/tmp', 'delayed task', {}, { cb = function() end })
check(wait_for(function() return marker_seen ~= nil end), 'lead send was not attempted')
visible.text = marker_seen
send_callback(nil, 'transport error lost the reply')
for id, record in pairs(State.readonly_records()) do
  if record.marker == marker_seen then comp = id end
end
check(comp ~= nil, 'lost send reply left no composition record')
if State.readonly(comp).status ~= 'settled' then Lead.reconcile() end
check(wait_for(function() return State.readonly(comp).status == 'settled' end),
  'delayed visibility did not recover the composition')
check(State.readonly(comp).reply == 'RECOVERED', 'recovered reply was not stored')
print('lead_recovery: delayed send reply ok')

-- 2. Settle event arrives before the send returns; the buffer must bind it.
for id in pairs(State.readonly_records()) do State.remove_readonly(id) end
install_stubs()
new_visible('run-fast')
Lead.send('/tmp', 'buffered settle task', {}, { cb = function() end })
check(wait_for(function() return marker_seen ~= nil and send_callback ~= nil end),
  'second lead send was not attempted')
local run_id = 'run-fast'
Lead.on_settled({ threadId = lead_id, runId = run_id, outcome = 'completed' })
send_callback({ runId = run_id, delivery = 'started' }, nil)
local buffered_comp
for id, record in pairs(State.readonly_records()) do buffered_comp = id end
check(wait_for(function() return State.readonly(buffered_comp).status == 'settled' end),
  'pre-send settle event was not bound')
print('lead_recovery: settle before send reply ok')

-- 3. No buffered event: authoritative reconcile settles from the run id.
for id in pairs(State.readonly_records()) do State.remove_readonly(id) end
install_stubs()
new_visible('run-reconcile')
Lead.send('/tmp', 'authoritative reconcile task', {}, { cb = function() end })
check(wait_for(function() return send_callback ~= nil end), 'third lead send was not attempted')
send_callback({ runId = 'run-reconcile', delivery = 'started' }, nil)
local reconciled
for id, record in pairs(State.readonly_records()) do reconciled = id end
if State.readonly(reconciled).status ~= 'settled' then Lead.reconcile() end
check(wait_for(function() return State.readonly(reconciled).status == 'settled' end),
  'authoritative reconcile did not settle a running composition')
print('lead_recovery: authoritative reconcile ok')

restore()
print('lead_recovery_specs: PASS')
