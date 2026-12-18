-- Headless unit specs for t3courier.nvim. Run via tests/run.sh.
local root = assert(os.getenv('T3COURIER_TEST_ROOT'), 'T3COURIER_TEST_ROOT is not set')
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path

local function check(cond, msg)
  if not cond then error(msg, 2) end
end

local function wait_for(predicate, ms)
  return vim.wait(ms or 3000, predicate, 20)
end

local Util = require('t3courier.util')
local Context = require('t3courier.context')
local State = require('t3courier.state')
local Review = require('t3courier.review')
local Blink = require('t3courier.blink')
local Notify = require('t3courier.notify')

-- External writes keep an unmodified loaded buffer in sync (no stale-write prompt).
local sync_path = root .. '/write-sync.txt'
local f = assert(io.open(sync_path, 'w')); f:write('old\n'); f:close()
local sync_buf = vim.fn.bufadd(sync_path)
vim.fn.bufload(sync_buf)
vim.api.nvim_win_set_buf(0, sync_buf)
check(Util.write_file(sync_path, 'new\n'), 'write_file failed')
check(table.concat(vim.api.nvim_buf_get_lines(sync_buf, 0, -1, false), '\n') == 'new',
  'loaded buffer was not synced after an external write')
check(vim.bo[sync_buf].modified == false, 'synced buffer was left modified')
vim.api.nvim_buf_delete(sync_buf, { force = true })
os.remove(sync_path)
print('unit_specs: external write keeps buffers in sync ok')

-- Every module parses.
local files = vim.fn.globpath(root .. '/lua/t3courier', '*.lua', true, true)
check(#files > 0, 'no Lua modules found')
for _, file in ipairs(files) do
  local chunk, err = loadfile(file)
  check(chunk, 'syntax error in ' .. file .. ': ' .. tostring(err))
end
print(('unit_specs: %d modules parsed'):format(#files))

-- Util.relpath guards empty paths.
check(Util.relpath('', '/tmp') == '', 'relpath("") should be empty')

-- Context.capture normalizes buffer 0 to the current buffer and builds tokens
-- from the captured buffer, never from the composer window.
local tmp = assert(os.getenv('T3COURIER_TEST_TMP'), 'T3COURIER_TEST_TMP is not set')
vim.cmd('cd ' .. tmp)
local src_path = tmp .. '/t3-unit-src.lua'
local src = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(src, src_path)
vim.api.nvim_buf_set_lines(src, 0, -1, false, { 'one', 'two', 'three' })
vim.api.nvim_win_set_buf(0, src)
vim.api.nvim_win_set_cursor(0, { 3, 0 })
local src_win = vim.api.nvim_get_current_win()
local ref = Context.capture(0, 2, 2)
check(ref.bufnr == src, 'buffer 0 was not normalized to the current buffer')
check(ref.path == 't3-unit-src.lua', 'unexpected captured path: ' .. ref.path)
check(Context.token(ref) == '@t3-unit-src.lua:L2', 'unexpected reference token: ' .. Context.token(ref))
check(Context.token(nil) == '', 'nil ref should produce an empty token')

-- @last / @lastline resolve against the source buffer/win, not the cursor in
-- the composer, and arbitrary @words are left as relative paths.
local comp = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(comp, 0, -1, false, { '@last', '@lastline', '@this', '@buffer', '@some/path:L4' })
vim.cmd 'botright vsplit'
vim.api.nvim_win_set_buf(0, comp)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
local prompt = Context.build_prompt(vim.api.nvim_buf_get_lines(comp, 0, -1, false), src, tmp, src_win)
local lines = vim.split(prompt, '\n', { plain = true })
check(lines[1] == 't3-unit-src.lua', '@last should be the source file without a line: ' .. lines[1])
check(lines[2]:match ':L3$', '@lastline should use the source window line: ' .. lines[2])
check(lines[3]:match ':L3$', '@this should alias @lastline: ' .. lines[3])
check(lines[4] == 't3-unit-src.lua', '@buffer should be the source file: ' .. lines[4])
check(lines[5] == 'some/path:L4', 'arbitrary @paths should lose the @: ' .. lines[5])
print('unit_specs: context tokens ok')

-- State: per-project threads and global id lookup.
local project_key = '/tmp/opencode/t3-unit-project'
local thread = { id = 'unit-thr', title = 'unit', root = project_key, status = 'done' }
State.set_thread(thread.id, thread, project_key)
check(State.thread(thread.id, project_key).title == 'unit', 'thread lookup failed')
State.project('/tmp/opencode/other-project').threads['other-thr'] = { id = 'other-thr' }
check(State.find_thread('other-thr') ~= nil, 'find_thread should scan all projects')
check(State.find_thread('missing') == nil, 'find_thread returned a thread for an unknown id')
State.remove_thread(thread.id, project_key)
print('unit_specs: state ok')

-- Review: both courier-style and git-style conflict markers are recognized,
-- including indentation; clearing removes state.
local rbuf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(rbuf, 0, -1, false, {
  '  <<<<<<< ours', '  ours line', '  =======', '  theirs line', '  >>>>>>> theirs',
})
check(Review.count(rbuf) == 1, 'git-style indented conflict was not parsed')
local sbuf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(sbuf, 0, -1, false, { 'a', 'b' })
Review.show({ { bufnr = sbuf, start = 1, stop = 2, ours = { 'A' }, theirs = { 'B' } } })
check(Review.count(sbuf) == 1, 'Review.show did not insert a conflict block')
local shown = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
check(not table.concat(shown, '\n'):find('CUSTOM', 1, true), 'CUSTOM should not appear by default')
vim.api.nvim_win_set_buf(0, sbuf)
local marker = shown[1]
vim.api.nvim_buf_set_lines(sbuf, 0, 1, false, { marker .. ' edited' })
vim.cmd 'doautocmd TextChanged'
check(vim.api.nvim_buf_get_lines(sbuf, 0, 1, false)[1] == marker, 'edited review marker was not restored')

-- A CUSTOM section added on demand is still one block, and clear removes all
-- marker rows, including the custom pair.
vim.api.nvim_buf_set_lines(sbuf, #shown, #shown, false, {
  '<<<<<<< CUSTOM', 'my version', '>>>>>>> CUSTOM',
})
check(Review.count(sbuf) == 1, 'CUSTOM section broke conflict parsing')
Review.clear(sbuf)
check(Review.count(sbuf) == 0, 'Review.clear did not remove the block')

-- Accept-all clears every block, including buffers not shown in a window.
local a1 = vim.api.nvim_create_buf(false, true)
local a2 = vim.api.nvim_create_buf(false, true)
Review.show({
  { bufnr = a1, start = 1, stop = 1, ours = { 'keep' }, theirs = { 'drop' } },
  { bufnr = a2, start = 1, stop = 1, ours = { 'keep2' }, theirs = { 'drop2' } },
})
Review.accept_all('ours')
check(Review.count(a1) == 0 and Review.count(a2) == 0, 'accept_all left review blocks')
check(#Review.buffers_with_blocks() == 0, 'accept_all left buffers with blocks')
-- A CUSTOM section must belong only to the block it follows; accepting an
-- earlier block must not delete intervening content or a later block.
local mb = vim.api.nvim_create_buf(false, true)
Review.show({
  { bufnr = mb, start = 1, stop = 1, ours = { '1' }, theirs = { '2' } },
  { bufnr = mb, start = 2, stop = 2, ours = { '3' }, theirs = { '4' } },
})
vim.api.nvim_buf_set_lines(mb, 5, 5, false, { 'keep' }) -- after block 1
local after_keep = vim.api.nvim_buf_get_lines(mb, 0, -1, false)
local block2_theirs = nil
for i = #after_keep, 1, -1 do
  if after_keep[i]:match '^>>>>>>> THEIRS' then block2_theirs = i break end
end
check(block2_theirs, 'could not find block 2 marker')
vim.api.nvim_buf_set_lines(mb, block2_theirs, block2_theirs, false, {
  '<<<<<<< CUSTOM', '5', '>>>>>>> CUSTOM',
})
vim.api.nvim_win_set_buf(0, mb)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal ao'
local survivor = table.concat(vim.api.nvim_buf_get_lines(mb, 0, -1, false), '\n')
check(survivor:find('keep', 1, true) and survivor:find('CUSTOM', 1, true),
  'accepting block 1 destroyed later content: ' .. survivor)
print('unit_specs: multi-block custom isolation ok')

-- Zero-width (insertion) blocks must insert, not replace the preceding line.
local ib = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(ib, 0, -1, false, { 'a', 'b' })
Review.show({ { bufnr = ib, start = 2, stop = 1, ours = {}, theirs = { 'x' } } })
vim.api.nvim_win_set_buf(0, ib)
vim.api.nvim_win_set_cursor(0, { 3, 0 }) -- inside the inserted block
vim.cmd 'normal at'
local inserted = vim.api.nvim_buf_get_lines(ib, 0, -1, false)
check(table.concat(inserted, '|') == 'a|x|b', 'insertion block corrupted buffer: ' .. table.concat(inserted, '|'))
print('unit_specs: insertion hunk ok')

-- CUSTOM keymaps: co seeds from ours, ct from theirs, ce is empty, ac accepts.
local cb = vim.api.nvim_create_buf(false, true)
Review.show({ { bufnr = cb, start = 1, stop = 1, ours = { 'mine' }, theirs = { 'agent' } } })
vim.api.nvim_win_set_buf(0, cb)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal co'
check(table.concat(vim.api.nvim_buf_get_lines(cb, 0, -1, false), '\n'):find('mine.*mine', 1),
  'co did not seed CUSTOM from ours')
vim.cmd 'normal ct'
check(table.concat(vim.api.nvim_buf_get_lines(cb, 0, -1, false), '\n'):find('agent.*agent', 1),
  'ct did not re-seed CUSTOM from theirs')
vim.cmd 'normal ac'
check(table.concat(vim.api.nvim_buf_get_lines(cb, 0, -1, false), '\n') == 'agent',
  'ac did not accept CUSTOM')
print('unit_specs: custom keymaps ok')

-- Anomaly-era state keys are dropped when loading old state files.
local legacy_path = State.path()
local legacy = {
  version = 1, cursors = {},
  projects = { [project_key] = { threads = {}, cases = { x = {} }, history = { y = {} } } },
}
local lf = assert(io.open(legacy_path, 'w'))
lf:write(vim.json.encode(legacy))
lf:close()
State.load()
local cleaned = State.project(project_key)
check(cleaned.cases == nil and cleaned.history == nil, 'legacy anomaly state was not dropped')
print('unit_specs: state migration ok')

-- Two settle events in the same second must both be handled (dedupe by eventId).
local Threads = require('t3courier.threads')
local settle_count = 0
Threads.setup({ on_settled = function() settle_count = settle_count + 1 end })
local dedupe_root = tmp .. '/dedupe-project'
State.set_thread('dedupe-thr', { id = 'dedupe-thr', root = dedupe_root, status = 'done' }, dedupe_root)
local original_read = Threads.read
Threads.read = function(_, cb) cb({ messages = {} }, nil) end
Threads.on_settled({ threadId = 'dedupe-thr', outcome = 'completed' }, { eventId = 'evt-one' })
Threads.on_settled({ threadId = 'dedupe-thr', outcome = 'completed' }, { eventId = 'evt-one' })
vim.wait(100, function() return false end)
check(settle_count == 1, 'a duplicate eventId was handled twice: ' .. settle_count)
Threads.on_settled({ threadId = 'dedupe-thr', outcome = 'completed' }, { eventId = 'evt-two' })
check(wait_for(function() return settle_count >= 2 end),
  'two distinct settle events were deduped into one: ' .. settle_count)
Threads.read = original_read
print('unit_specs: settle dedupe ok')

-- Section shading covers the last line, including one-line sections.
local shb = vim.api.nvim_create_buf(false, true)
Review.show({ { bufnr = shb, start = 2, stop = 3, ours = { 'a', 'b' }, theirs = { 'c', 'd' } } })
local ns = vim.api.nvim_create_namespace('t3courier_review')
local marks = vim.api.nvim_buf_get_extmarks(shb, ns, 0, -1, { details = true })
local ours_mark
for _, m in ipairs(marks) do
  if m[4] and m[4].hl_group == 'T3CourierReviewOurs' then ours_mark = m end
end
check(ours_mark and ours_mark[4].end_row and ours_mark[4].end_row > ours_mark[2],
  'shading missed the last OURS line: ' .. vim.inspect(marks))
-- Content that looks like a marker must not be mistaken for block structure.
local mb2 = vim.api.nvim_create_buf(false, true)
Review.show({ {
  bufnr = mb2, start = 1, stop = 3,
  ours = { 'Title', '=======', 'old' }, theirs = { 'Title', '=======', 'new' },
} })
vim.api.nvim_win_set_buf(0, mb2)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal at'
local marker_content = table.concat(vim.api.nvim_buf_get_lines(mb2, 0, -1, false), '\n')
check(marker_content == 'Title\n=======\nnew', 'marker-like content corrupted: ' .. marker_content)
print('unit_specs: marker-like content ok')

print('unit_specs: section shading ok')

-- Inserting into an empty file replaces the phantom empty line, no trailing line.
local eb = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(eb, 0, -1, false, { '' })
Review.show({ { bufnr = eb, start = 1, stop = 1, ours = { '' }, theirs = { 'x' } } })
vim.api.nvim_win_set_buf(0, eb)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal at'
local empty_result = vim.api.nvim_buf_get_lines(eb, 0, -1, false)
check(#empty_result == 1 and empty_result[1] == 'x',
  'empty-file insertion left a trailing line: ' .. vim.inspect(empty_result))
print('unit_specs: empty-file insertion ok')

-- Resolve callbacks are keyed by buffer, so one merge cannot overwrite another.
local b1 = vim.api.nvim_create_buf(false, true)
local b2 = vim.api.nvim_create_buf(false, true)
Review.show({ { bufnr = b1, start = 1, stop = 1, ours = { '1' }, theirs = { '2' } } })
Review.show({ { bufnr = b2, start = 1, stop = 1, ours = { '3' }, theirs = { '4' } } })
-- Navigation spans every buffer with blocks, including ones never shown in a window.
vim.api.nvim_win_set_buf(0, b1)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
Review.find_next()
check(vim.api.nvim_get_current_buf() == b2, 'find_next did not cross to the next review buffer')
Review.find_next()
check(vim.api.nvim_get_current_buf() ~= b2 and Review.count(0) > 0,
  'find_next did not wrap to another review buffer')
print('unit_specs: cross-buffer review navigation ok')

local called1, called2 = 0, 0
Review.set_on_resolved(b1, function() called1 = called1 + 1 end)
Review.set_on_resolved(b2, function() called2 = called2 + 1 end)
vim.api.nvim_win_set_buf(0, b1)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal ao'
check(called1 == 1 and called2 == 0,
  ('resolve callbacks are not buffer-local: %d/%d'):format(called1, called2))

local extra_calls = 0
Review.set_on_resolved(b2, function() extra_calls = extra_calls + 1 end)
vim.api.nvim_win_set_buf(0, b2)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal ao'
check(called2 == 1 and extra_calls == 1,
  ('callbacks on one buffer were overwritten: %d/%d'):format(called2, extra_calls))
print('unit_specs: per-buffer resolve callbacks ok')

print('unit_specs: review ok')

-- Blink: the module exports the source class blink.cmp actually loads.
check(type(Blink.new) == 'function', 'blink module must export Source.new')
check(type(Blink.setup) == 'function', 'blink module must export setup')
local source = Blink.new({}, { opts = {} })
check(source:enabled() == false, 'source should be disabled while composer is closed')
local resolved = false
source:get_completions({ line = '@la', cursor = { 1, 3 } }, function(result)
  local labels = {}
  for _, item in ipairs(result.items or {}) do labels[item.label] = true end
  check(labels['@last'] and labels['@lastline'], 'completion should offer @last and @lastline')
  resolved = true
end)
check(wait_for(function() return resolved end), 'get_completions did not resolve')
print('unit_specs: blink ok')

-- Notify: coalesced messages use the per-kind hint.
local captured = {}
local original_notify = vim.notify
vim.notify = function(msg, _, opts)
  captured[#captured + 1] = { msg = msg, opts = opts }
end
Notify.notify('input', 'first thread needs input')
Notify.notify('input', 'second thread needs input')
check(wait_for(function() return #captured > 0 end, 2000), 'notification was not flushed')
vim.notify = original_notify
local input_msg
for _, entry in ipairs(captured) do
  if entry.msg:find('<leader>ca', 1, true) then input_msg = entry.msg end
end
check(input_msg and input_msg:find('(+1 more)', 1, true),
  'input messages were not coalesced: ' .. vim.inspect(captured))
check(input_msg, 'input hint is wrong: ' .. vim.inspect(captured))
print('unit_specs: notify ok')

-- Sticky sends must replace a real id returned by vim.notify, never a made-up
-- string key (nvim-notify errors with "Invalid notification to replace").
local next_id, sent = 0, {}
vim.notify = function(msg, _, opts)
  local replace = opts.replace
  if replace ~= nil then
    local valid = false
    for _, entry in ipairs(sent) do
      if entry.id == replace then valid = true break end
    end
    check(type(replace) == 'number' and valid,
      'sticky notify passed an invalid replace id: ' .. vim.inspect(replace))
  end
  next_id = next_id + 1
  sent[#sent + 1] = { id = next_id, msg = msg }
  return { id = next_id }
end
Notify.notify('report', 'first')
check(wait_for(function() return #sent == 1 end, 2000), 'first sticky notify not flushed')
Notify.notify('report', 'second')
check(wait_for(function() return #sent == 2 end, 2000), 'second sticky notify not flushed')
Notify.clear('report')
check(sent[#sent].msg == '', 'clear did not replace the current notification')
vim.notify = original_notify
print('unit_specs: notify replace ids ok')

-- Lead: readonly compositions go to one lead thread with queue mode, a stable
-- marker, and the read-only instruction only on the first message.
check(loadfile(root .. '/lua/t3courier/lead.lua'), 'lead.lua does not parse')
local Lead = require('t3courier.lead')
local MCP = require('t3courier.mcp')
local saved_ensure, saved_model, saved_tool = MCP.ensure_project, MCP.default_model, MCP.tool
local sends = {}
MCP.ensure_project = function(_, cb) cb('fake-project') end
MCP.default_model = function(cb) cb(nil) end
MCP.tool = function(name, args, cb)
  if name == 't3_thread_read' then cb({ messages = {} }) return end
  if name == 't3_thread_send' then
    sends[#sends + 1] = { args = args }
    cb({ runId = 'run-lead-' .. #sends, delivery = 'started' })
    return
  end
  cb(nil, 'unexpected tool ' .. name)
end
State.set_lead('fake-project', {
  id = 'lead-1', link = 'link-1', project_id = 'fake-project',
  status = 'ready', instructed = true, runtimeMode = 'full-access',
})
local comp
Lead.send('/tmp', 'hello lead', {}, { cb = function(c) comp = c end })
check(wait_for(function() return #sends == 1 end, 2000), 'lead send was not issued')
check(sends[1].args.threadId == 'lead-1' and sends[1].args.mode == 'queue',
  'readonly send must be queue mode on the lead: ' .. vim.inspect(sends[1].args))
check(sends[1].args.message:find('t3courier-composition:', 1, true),
  'readonly message missing composition marker')
check(not sends[1].args.message:find('operating read-only', 1, true),
  'read-only instruction repeated after first message')
check(comp and comp.run_id == 'run-lead-1', 'readonly run id not bound')
local stored = comp and State.readonly(comp.id)
check(stored and stored.status == 'running', 'readonly composition not persisted')
MCP.ensure_project, MCP.default_model, MCP.tool = saved_ensure, saved_model, saved_tool
print('unit_specs: lead readonly send ok')

-- Patch helpers must support explicit clears via State.UNSET.
local clear_root = tmp .. '/patch-clear-project'
State.set_thread('clear-thr', {
  id = 'clear-thr', root = clear_root, status = 'running', settled_run = 'evt-x',
}, clear_root)
State.patch_thread('clear-thr', clear_root, { settled_run = State.UNSET })
local cleared = State.thread('clear-thr', clear_root)
check(cleared and cleared.settled_run == nil, 'State.UNSET did not clear a field')
print('unit_specs: patch nil clearing ok')

-- Writing the composer buffer sends the draft with its chosen mode.
local Composer = require('t3courier.composer')
local sent_mode, sent_prompt, sent_count = nil, nil, 0
Composer.set_send_handler(function(mode, prompt, _, _, done)
  sent_mode, sent_prompt = mode, prompt
  sent_count = sent_count + 1
  if done then done() end
end)
Composer.open(nil, 'write')
local draft_buf = Composer.state().bufnr
vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { 'save-send prompt' })
vim.cmd 'w'
check(wait_for(function() return sent_mode ~= nil end), 'composer :w did not send')
check(vim.bo[draft_buf].modified == false, 'composer buffer stayed modified after :w')
check(sent_mode == 'write' and sent_prompt and sent_prompt:find('save-send prompt', 1, true),
  'composer :w sent the wrong mode or prompt: ' .. tostring(sent_mode) .. ' / ' .. tostring(sent_prompt))
Composer.close()

local saved_confirm = vim.fn.confirm
vim.fn.confirm = function() return 2 end
sent_mode = nil
Composer.open()
vim.api.nvim_buf_set_lines(Composer.state().bufnr, 0, -1, false, { 'ask-mode prompt' })
vim.cmd 'w'
check(wait_for(function() return sent_mode ~= nil end), 'composer :w did not ask for a mode')
check(sent_mode == 'readonly', 'composer :w did not use the chosen mode')
vim.fn.confirm = saved_confirm
Composer.close()

-- :wa from another window must not send the draft.
local before_wa = sent_count
Composer.open(nil, 'write')
vim.api.nvim_buf_set_lines(Composer.state().bufnr, 0, -1, false, { 'wa draft' })
vim.cmd 'vsplit'
local other = vim.api.nvim_create_buf(false, true)
pcall(vim.api.nvim_buf_set_name, other, vim.fn.tempname())
vim.api.nvim_win_set_buf(0, other)
vim.cmd 'wa'
vim.wait(200, function() return false end)
check(sent_count == before_wa, 'composer draft was sent by :wa from another window')
vim.api.nvim_win_close(0, true)
Composer.close(nil, true)
check(not Composer.is_open(), 'discarding a modified draft did not close the composer')

-- A direct cw/cr send closes the composer it came from.
local tabs_before = vim.fn.tabpagenr('$')
Composer.set_send_handler(function(_, _, _, _, done, _, sent_bufnr)
  if done then done() end
  Composer.close(sent_bufnr)
end)
Composer.open(nil, 'write')
vim.api.nvim_buf_set_lines(Composer.state().bufnr, 0, -1, false, { 'direct send' })
Composer.send('write')
check(not Composer.is_open(), 'direct send did not close the composer')
check(vim.fn.tabpagenr('$') == tabs_before, 'direct send left the composer tab open')

-- Async failure restores the draft; :w during an in-flight send leaves it clean.
local pending_done
Composer.set_send_handler(function(_, _, _, _, done)
  pending_done = done
end)
Composer.open(nil, 'write')
local async_buf = Composer.state().bufnr
vim.api.nvim_buf_set_lines(async_buf, 0, -1, false, { 'async failure' })
Composer.send('write')
check(pending_done ~= nil, 'send handler did not receive a completion callback')
vim.cmd 'w'
vim.wait(100, function() return false end)
check(vim.bo[async_buf].modified == false, ':w during an in-flight send dirtied the draft')
pending_done(false)
check(Composer.is_open() and vim.bo[async_buf].modified == true,
  'async send failure did not restore the unsent draft')
Composer.close(nil, true)

-- Reply drafts show recent thread history above the composer.
local saved_tool2 = MCP.tool
local history_text = 'history line'
MCP.tool = function(name, _, cb)
  if name == 't3_thread_read' then
    cb({ items = { { type = 'user_message', text = history_text } } })
  else
    cb(nil, 'unexpected tool ' .. name)
  end
end
local saved_splitbelow = vim.o.splitbelow
vim.o.splitbelow = true -- the user's config; orientation must not depend on it
Composer.reply('reply-thread')
local hist_win = Composer.state().history_win
check(wait_for(function()
  return hist_win and vim.api.nvim_win_is_valid(hist_win)
    and #vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(hist_win), 0, -1, false) > 0
end), 'reply history pane did not load')
check(#vim.api.nvim_tabpage_list_wins(vim.api.nvim_get_current_tabpage()) == 3,
  'reply composer does not have three panes')
check(hist_win ~= Composer.state().win, 'history and composer share a window')
check(vim.fn.win_screenpos(hist_win)[1] < vim.fn.win_screenpos(Composer.state().win)[1],
  'history pane is not above the composer')
check(vim.wo[hist_win].winbar:find('thread history', 1, true) ~= nil,
  'history window has no winbar')

-- Retargeting an open composer must preserve the draft and reload history.
local draft_buf = Composer.state().bufnr
vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { 'retarget draft' })
history_text = 'history two'
Composer.reply('reply-thread-2')
local history_after = ''
vim.wait(300, function()
  if vim.api.nvim_win_is_valid(hist_win) then
    history_after = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(hist_win), 0, -1, false), '\n')
  end
  return history_after:find('history two', 1, true) ~= nil
end)
check(history_after:find('history two', 1, true),
  'retargeted composer did not reload history: ' .. history_after)
check(vim.bo[draft_buf].buftype == 'acwrite'
  and table.concat(vim.api.nvim_buf_get_lines(draft_buf, 0, -1, false), '\n') == 'retarget draft',
  'retargeting corrupted the draft buffer')

-- Creating the history pane for an already-open, modified draft must not error.
Composer.close(nil, true)
Composer.open(nil, 'write')
local fresh_draft = Composer.state().bufnr
vim.api.nvim_buf_set_lines(fresh_draft, 0, -1, false, { 'draft before history' })
history_text = 'history fresh'
local reply_ok = pcall(Composer.reply, 'fresh-thread')
check(reply_ok, 'creating history for an open modified draft failed')
check(vim.bo[fresh_draft].buftype == 'acwrite'
  and table.concat(vim.api.nvim_buf_get_lines(fresh_draft, 0, -1, false), '\n') == 'draft before history',
  'creating history corrupted the open draft')
check(#vim.api.nvim_tabpage_list_wins(vim.api.nvim_get_current_tabpage()) == 3,
  'creating history did not produce three panes')
vim.o.splitbelow = saved_splitbelow
MCP.tool = saved_tool2
Composer.close(nil, true)
print('unit_specs: composer save-to-send ok')

print('unit_specs: PASS')
