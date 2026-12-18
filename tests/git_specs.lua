-- Git-backed integration specs for the merge pipeline.
-- Everything is created under T3COURIER_TEST_TMP. Run via tests/run.sh.
local tmp = assert(os.getenv('T3COURIER_TEST_TMP'), 'T3COURIER_TEST_TMP is not set')
local root = assert(os.getenv('T3COURIER_TEST_ROOT'), 'T3COURIER_TEST_ROOT is not set')
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path

local function check(cond, msg)
  if not cond then error(msg, 2) end
end

local function wait_for(predicate, ms)
  return vim.wait(ms or 5000, predicate, 20)
end

local State = require('t3courier.state')
local Merge = require('t3courier.merge')
local Review = require('t3courier.review')

local function sh(cmd)
  local out = vim.fn.system(cmd)
  check(vim.v.shell_error == 0, cmd .. ' failed: ' .. tostring(out))
  return vim.trim(out)
end

local repo, worktree = tmp .. '/merge-repo', tmp .. '/merge-wt'
vim.fn.mkdir(repo, 'p')
sh('git -C ' .. repo .. ' init -q -b main')
sh('git -C ' .. repo .. ' config user.email test@example.invalid')
sh('git -C ' .. repo .. ' config user.name T3CourierTest')
vim.fn.writefile({ 'base line' }, repo .. '/file.txt')
vim.fn.writefile({ 'base other' }, repo .. '/other.txt')
vim.fn.writefile({ 'base gone' }, repo .. '/gone.txt')
sh('git -C ' .. repo .. ' add -A')
sh('git -C ' .. repo .. ' commit -q -m init')
sh('git -C ' .. repo .. ' worktree add -q -b agent ' .. worktree)
local base = sh('git -C ' .. worktree .. ' rev-parse HEAD')

local thread = {
  id = 'merge-thr', title = 'merge test', root = repo, worktree = worktree,
  base_commit = base, mode = 'write', refs = { { path = 'file.txt' } },
  user_files = {}, agent_files = {}, status = 'done', started_at = 1,
}
State.set_thread(thread.id, thread, repo)

-- Collect sees uncommitted and untracked agent files.
vim.fn.writefile({ 'agent line' }, worktree .. '/file.txt')
vim.fn.writefile({ 'new agent file' }, worktree .. '/new.txt')
local collected
Merge.collect(thread, function(files) collected = files end)
check(wait_for(function() return collected ~= nil end), 'Merge.collect did not complete')
check(vim.tbl_contains(collected, 'file.txt'), 'collect missed the edited file')
check(vim.tbl_contains(collected, 'new.txt'), 'collect missed the untracked file')
print('git_specs: agent file collection ok')

-- Non-overlap merge: user edits another file (unstaged), agent edits file.txt.
-- Agent changes appear as review blocks instead of being copied silently.
vim.fn.writefile({ 'user other' }, repo .. '/other.txt')
thread.agent_files = collected
thread.user_files = {}
thread.merged = nil
State.set_thread(thread.id, thread, repo)
vim.cmd('cd ' .. repo)
Merge.start()
local buf = vim.fn.bufadd(repo .. '/file.txt')
check(wait_for(function()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return table.concat(lines, '\n'):find('<<<<<<< OURS', 1, true) ~= nil
end), 'non-overlap merge did not produce review blocks')
vim.fn.bufload(buf)
local shown = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
check(shown:match '<<<<<<< OURS' and shown:match '>>>>>>> THEIRS', 'review blocks missing: ' .. shown)
check(not shown:find('CUSTOM', 1, true), 'CUSTOM must not appear by default')
check(Review.count(buf) == 1, 'review module did not detect the block')
check(vim.fn.readfile(repo .. '/other.txt')[1] == 'user other', 'user edit was clobbered')
check(vim.fn.filereadable(repo .. '/new.txt') == 1, 'new agent file was not ported back')

-- Accept theirs with the buffer-local keymap; OURS/THEIRS sections collapse.
vim.api.nvim_win_set_buf(0, buf)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal at'
local resolved = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
check(resolved == 'agent line', 'accepting theirs failed: ' .. resolved)
check(Review.count(buf) == 0, 'review state was not cleared')
check(State.thread(thread.id, repo).merged == true, 'thread was not marked merged after review')
check(State.thread(thread.id, repo).status == 'settled', 'accepted thread was not settled')
print('git_specs: non-overlap merge + review ok')

-- Overlap: both sides changed file.txt since the base. The agent must be asked
-- to reapply; simulating its completion must produce a fresh review block.
local Threads = require('t3courier.threads')
local original_send = Threads.send
Threads.send = function() end
local overlap_thread = State.thread(thread.id, repo)
overlap_thread.merged = nil
overlap_thread.status = 'done'
State.set_thread(overlap_thread.id, overlap_thread, repo)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'ours line' })
vim.bo[buf].modified = false
vim.fn.writefile({ 'ours line' }, repo .. '/file.txt')
vim.fn.writefile({ 'theirs line' }, worktree .. '/file.txt')
Merge.start()
check(wait_for(function() return State.thread(thread.id, repo).reconciling == true end),
  'overlap did not hand the file back to the agent')
-- Simulate the agent reapplying its change on top of ours in the worktree.
vim.fn.writefile({ 'theirs line' }, worktree .. '/file.txt')
Merge.on_settled(State.thread(thread.id, repo))
local after_rebase = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
check(after_rebase:match 'ours line' and after_rebase:match 'theirs line',
  'reconciled review block missing: ' .. after_rebase)
Threads.send = original_send
Review.clear(buf)
print('git_specs: overlap rebase + review ok')

-- A failed rebase send must unlock buffers and allow a retry.
Threads.send = function(_, _, opts) if opts and opts.cb then opts.cb(false) end end
local retry = State.thread(thread.id, repo)
retry.merged, retry.reconciling, retry.status = nil, nil, 'done'
State.set_thread(retry.id, retry, repo)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'ours again' })
vim.bo[buf].modified = false
vim.fn.writefile({ 'ours again' }, repo .. '/file.txt')
vim.fn.writefile({ 'theirs again' }, worktree .. '/file.txt')
Merge.start()
check(vim.bo[buf].modifiable == false, 'merge did not lock in-scope buffers')
check(wait_for(function() return vim.bo[buf].modifiable == true end),
  'buffers stayed locked after a failed rebase send')
Threads.send = original_send
sh('git -C ' .. worktree .. ' checkout -- file.txt')
print('git_specs: failed rebase recovers ok')

-- An agent deletion is reviewable; accepting THEIRS actually deletes the file.
local del_thread = {
  id = 'del-thr', title = 'deletion', root = repo, worktree = worktree,
  base_commit = sh('git -C ' .. worktree .. ' rev-parse HEAD'), mode = 'write', refs = { { path = 'gone.txt' } },
  user_files = {}, agent_files = { 'gone.txt' }, status = 'done', started_at = 2,
}
State.set_thread(del_thread.id, del_thread, repo)
-- User version matches the base (no overlap); the agent deleted it.
vim.fn.writefile({ 'base gone' }, repo .. '/gone.txt')
pcall(vim.fn.delete, worktree .. '/gone.txt')
local gbuf = vim.fn.bufadd(repo .. '/gone.txt')
vim.fn.bufload(gbuf)
Merge.start()
check(wait_for(function()
  return table.concat(vim.api.nvim_buf_get_lines(gbuf, 0, -1, false), '\n'):find('<<<<<<< OURS', 1, true) ~= nil
end), 'agent deletion did not produce a review block')
vim.api.nvim_win_set_buf(0, gbuf)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal at'
check(vim.fn.filereadable(repo .. '/gone.txt') == 0, 'accepting THEIRS did not delete the file')
print('git_specs: deletion review ok')

-- Retrying <leader>cR with unresolved blocks must refuse, not corrupt the buffer.
local retry_root = tmp .. '/retry-repo'
local retry_wt = tmp .. '/retry-wt'
vim.fn.mkdir(retry_root, 'p')
sh('git -C ' .. retry_root .. ' init -q -b main')
sh('git -C ' .. retry_root .. ' config user.email t@example.invalid')
sh('git -C ' .. retry_root .. ' config user.name T3Test')
vim.fn.writefile({ 'base' }, retry_root .. '/r.txt')
sh('git -C ' .. retry_root .. ' add -A')
sh('git -C ' .. retry_root .. ' commit -q -m init')
sh('git -C ' .. retry_root .. ' worktree add -q -b retry ' .. retry_wt)
local retry_thread = {
  id = 'retry-thr', title = 'retry', root = retry_root, worktree = retry_wt,
  base_commit = sh('git -C ' .. retry_wt .. ' rev-parse HEAD'), mode = 'write',
  refs = { { path = 'r.txt' } }, user_files = {}, agent_files = { 'r.txt' },
  status = 'done', started_at = 5,
}
State.set_thread(retry_thread.id, retry_thread, retry_root)
vim.fn.writefile({ 'agent change' }, retry_wt .. '/r.txt')
vim.cmd('cd ' .. retry_root)
local retry_buf = vim.fn.bufadd(retry_root .. '/r.txt')
vim.fn.bufload(retry_buf)
Merge.start()
check(wait_for(function() return Review.count(retry_buf) >= 1 end), 'expected unresolved review blocks')
local before_retry = table.concat(vim.api.nvim_buf_get_lines(retry_buf, 0, -1, false), '\n')
Merge.start()
check(table.concat(vim.api.nvim_buf_get_lines(retry_buf, 0, -1, false), '\n') == before_retry,
  'retry with unresolved blocks modified the buffer')
Review.clear(retry_buf)
print('git_specs: mid-review retry refused ok')

-- Agent commits its change; an overlapping user edit must still rebase.
local committed_root = tmp .. '/committed-repo'
local committed_wt = tmp .. '/committed-wt'
vim.fn.mkdir(committed_root, 'p')
sh('git -C ' .. committed_root .. ' init -q -b main')
sh('git -C ' .. committed_root .. ' config user.email t@example.invalid')
sh('git -C ' .. committed_root .. ' config user.name T3Test')
vim.fn.writefile({ 'committed base' }, committed_root .. '/c.txt')
sh('git -C ' .. committed_root .. ' add -A')
sh('git -C ' .. committed_root .. ' commit -q -m init')
sh('git -C ' .. committed_root .. ' worktree add -q -b committed ' .. committed_wt)
local committed_base = sh('git -C ' .. committed_wt .. ' rev-parse HEAD')
local committed_thread = {
  id = 'committed-thr', title = 'committed', root = committed_root, worktree = committed_wt,
  base_commit = committed_base, mode = 'write', refs = { { path = 'c.txt' } },
  user_files = {}, agent_files = { 'c.txt' }, status = 'done', started_at = 10,
}
State.set_thread(committed_thread.id, committed_thread, committed_root)
vim.fn.writefile({ 'agent committed' }, committed_wt .. '/c.txt')
sh('git -C ' .. committed_wt .. ' add -A')
sh('git -C ' .. committed_wt .. ' commit -q -m "agent work"')
vim.fn.writefile({ 'user committed edit' }, committed_root .. '/c.txt')
vim.cmd('cd ' .. committed_root)
local committed_sent = false
Threads.send = function() committed_sent = true end
Merge.start()
check(wait_for(function() return State.thread('committed-thr', committed_root).reconciling == true end),
  'committed agent work did not trigger rebase')
check(committed_sent, 'agent was not asked to rebase after committed work')
Threads.send = original_send
Merge.cancel() -- clear the session left by this committed-work rebase
print('git_specs: committed agent overlap ok')

-- Cancel an in-progress merge: it must actually start, and cancel must free
-- the session so a subsequent merge is not rejected as "already in progress".
local cancel_thread = State.thread('committed-thr', committed_root)
cancel_thread.reconciling, cancel_thread.merged, cancel_thread.status = nil, nil, 'done'
State.set_thread(cancel_thread.id, cancel_thread, committed_root)
Threads.send = function(_, _, opts) if opts and opts.cb then opts.cb(true) end end
Merge.start()
check(wait_for(function() return State.thread('committed-thr', committed_root).reconciling == true end),
  'cancel test merge did not start')
Merge.cancel()
local notes = {}
local original_notify = vim.notify
vim.notify = function(msg, ...) notes[#notes + 1] = tostring(msg) end
Merge.start()
vim.wait(300, function() return #notes > 0 end)
vim.notify = original_notify
local stuck = false
for _, msg in ipairs(notes) do
  if msg:find('already in progress', 1, true) then stuck = true end
end
check(not stuck, 'cancel left the merge session stuck: ' .. table.concat(notes, '|'))
Merge.cancel()
Threads.send = original_send
print('git_specs: cancel frees merge session ok')

-- Accepting OURS for an agent-deleted empty file must keep the file.
local empty_root = tmp .. '/empty-repo'
local empty_wt = tmp .. '/empty-wt'
vim.fn.mkdir(empty_root, 'p')
sh('git -C ' .. empty_root .. ' init -q -b main')
sh('git -C ' .. empty_root .. ' config user.email t@example.invalid')
sh('git -C ' .. empty_root .. ' config user.name T3Test')
vim.fn.writefile({}, empty_root .. '/empty.txt')
sh('git -C ' .. empty_root .. ' add -A')
sh('git -C ' .. empty_root .. ' commit -q -m init')
sh('git -C ' .. empty_root .. ' worktree add -q -b empty ' .. empty_wt)
local empty_thread = {
  id = 'empty-thr', title = 'empty deletion', root = empty_root, worktree = empty_wt,
  base_commit = sh('git -C ' .. empty_wt .. ' rev-parse HEAD'), mode = 'write',
  refs = { { path = 'empty.txt' } }, user_files = {}, agent_files = { 'empty.txt' },
  status = 'done', started_at = 20,
}
State.set_thread(empty_thread.id, empty_thread, empty_root)
pcall(vim.fn.delete, empty_wt .. '/empty.txt')
vim.cmd('cd ' .. empty_root)
local empty_buf = vim.fn.bufadd(empty_root .. '/empty.txt')
vim.fn.bufload(empty_buf)
Merge.start()
check(wait_for(function() return Review.count(empty_buf) >= 1 end), 'empty deletion had no review block')
vim.api.nvim_win_set_buf(0, empty_buf)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal ao'
check(vim.fn.filereadable(empty_root .. '/empty.txt') == 1, 'accepting OURS deleted an empty file')
print('git_specs: empty-file deletion keep-ours ok')

-- A finished thread with no agent changes must not shadow older mergeable ones.
local shadow_root = tmp .. '/shadow-repo'
local shadow_wt = tmp .. '/shadow-wt'
local shadow_wt2 = tmp .. '/shadow-wt2'
vim.fn.mkdir(shadow_root, 'p')
sh('git -C ' .. shadow_root .. ' init -q -b main')
sh('git -C ' .. shadow_root .. ' config user.email t@example.invalid')
sh('git -C ' .. shadow_root .. ' config user.name T3Test')
vim.fn.writefile({ 'base' }, shadow_root .. '/s.txt')
sh('git -C ' .. shadow_root .. ' add -A')
sh('git -C ' .. shadow_root .. ' commit -q -m init')
sh('git -C ' .. shadow_root .. ' worktree add -q -b shadow ' .. shadow_wt)
sh('git -C ' .. shadow_root .. ' worktree add -q -b shadow2 ' .. shadow_wt2)
local shadow_base = sh('git -C ' .. shadow_wt .. ' rev-parse HEAD')
State.set_thread('old-thr', {
  id = 'old-thr', title = 'old', root = shadow_root, worktree = shadow_wt,
  base_commit = shadow_base, mode = 'write', refs = { { path = 's.txt' } },
  user_files = {}, agent_files = {}, status = 'done', started_at = 1,
}, shadow_root)
State.set_thread('new-thr', {
  id = 'new-thr', title = 'new', root = shadow_root, worktree = shadow_wt2,
  base_commit = shadow_base, mode = 'write', refs = {}, user_files = {},
  agent_files = {}, status = 'done', started_at = 2,
}, shadow_root)
vim.fn.writefile({ 'agent edit' }, shadow_wt .. '/s.txt')
-- Use an unnamed buffer so Util.root() follows the cwd, not an earlier file.
vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(false, true))
vim.cmd('cd ' .. shadow_root)
Merge.start()
check(wait_for(function() return State.thread('new-thr', shadow_root).merged == true end),
  'no-change thread was not marked merged')
Merge.start()
local shadow_buf = vim.fn.bufadd(shadow_root .. '/s.txt')
vim.fn.bufload(shadow_buf)
check(wait_for(function() return Review.count(shadow_buf) >= 1 end),
  'no-change thread shadowed an older mergeable thread')
vim.api.nvim_win_set_buf(0, shadow_buf)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd 'normal at'
check(State.thread('old-thr', shadow_root).merged == true or Review.count(shadow_buf) == 0,
  'older thread never became mergeable')
print('git_specs: no-change thread does not shadow ok')

print('git_specs: PASS')
