local State = require('t3courier.state')
local Threads = require('t3courier.threads')
local Notify = require('t3courier.notify')
local Util = require('t3courier.util')
local Save = require('t3courier.save')
local MCP = require('t3courier.mcp')

local M = {}

local session = nil

local function system_git(args, cwd, cb, stdin)
  vim.system(vim.list_extend({ 'git' }, args), { cwd = cwd, text = true, stdin = stdin }, vim.schedule_wrap(function(out)
    cb(out)
  end))
end

local function git(args, cwd, cb, stdin)
  system_git(args, cwd, function(out)
    cb(out.code == 0, vim.trim(out.stdout or ''), out.stderr or '', out.code)
  end, stdin)
end

local function scope(thread)
  local files = {}
  local function add(path)
    if path and path ~= '' and not vim.tbl_contains(files, path) then files[#files + 1] = path end
  end
  for _, ref in ipairs(thread.refs or {}) do add(ref.path) end
  for _, path in ipairs(thread.user_files or {}) do add(path) end
  for _, path in ipairs(thread.agent_files or {}) do add(path) end
  return files
end

local function lock_buffers(root, files)
  local locked = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == '' then
      local path = vim.api.nvim_buf_get_name(buf)
      if path ~= '' and vim.tbl_contains(files, Util.relpath(path, root)) then
        if vim.bo[buf].modifiable then
          vim.bo[buf].modifiable = false
          locked[#locked + 1] = buf
        end
      end
    end
  end
  return locked
end

local function unlock()
  if not session then return end
  for _, buf in ipairs(session.locked or {}) do
    if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].modifiable = true end
  end
  if session.card_win and vim.api.nvim_win_is_valid(session.card_win) then
    vim.api.nvim_win_close(session.card_win, true)
  end
  if session.card_buf and vim.api.nvim_buf_is_valid(session.card_buf) then
    vim.api.nvim_buf_delete(session.card_buf, { force = true })
  end
  session = nil
  vim.cmd 'silent! checktime'
end

local function card(thread, text)
  local lines = { ' T3: merging', '', ' ' .. thread.title, ' ' .. text, '', ' edits locked until review' }
  local width = math.min(64, vim.o.columns - 8)
  local height = #lines + 2
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  local win = vim.api.nvim_open_win(bufnr, false, {
    relative = 'editor', width = width, height = height,
    row = math.floor((vim.o.lines - height) / 2), col = math.floor((vim.o.columns - width) / 2),
    border = 'rounded', style = 'minimal', focusable = false, zindex = 40,
  })
  return bufnr, win
end

function M.capture_base(thread, cb)
  if not thread.worktree then if cb then cb() end return end
  git({ '-C', thread.worktree, 'rev-parse', 'HEAD' }, thread.root, function(ok, out)
    if ok and out ~= '' then
      thread.base_commit = out
      State.patch_thread(thread.id, thread.root, { base_commit = out })
    end
    if cb then cb() end
  end)
end

-- Agent changes = everything differing from the worktree's base commit,
-- including staged/committed edits, untracked files and deletions.
local function agent_files(thread, cb)
  if not thread.base_commit then
    Notify.error('Thread has no worktree base commit; cannot merge safely')
    cb({})
    return
  end
  local base = thread.base_commit
  local files = {}
  local function add(path)
    if path ~= '' and not vim.tbl_contains(files, path) then files[#files + 1] = path end
  end
  -- -z avoids quote-mangled paths; --no-renames keeps the old path visible as
  -- a deletion instead of silently losing it.
  system_git({ '-C', thread.worktree, 'diff', '--no-renames', '--name-only', '-z', base },
    thread.root, function(out)
      if out.code ~= 0 then
        Notify.error('Could not read agent diff: ' .. tostring(out.stderr))
        cb({})
        return
      end
      for path in ((out.stdout or '') .. '\0'):gmatch('([^%z]+)%z') do add(path) end
      system_git({ '-C', thread.worktree, 'ls-files', '--others', '--exclude-standard', '-z' },
        thread.root, function(untracked)
          if untracked.code ~= 0 then
            Notify.error('Could not list agent files: ' .. tostring(untracked.stderr))
            cb(files)
            return
          end
          for path in ((untracked.stdout or '') .. '\0'):gmatch('([^%z]+)%z') do add(path) end
          cb(files)
        end)
    end)
end

local function sha(data)
  return vim.fn.sha256(data or '')
end

-- A file overlaps when the user's current version differs from the commit the
-- agent started from. Such files always go back to the agent.
local function overlap_files(thread, files, cb)
  local base = thread.base_commit or 'HEAD'
  local overlap = {}
  local pending = #files
  if pending == 0 then cb(overlap) return end
  for _, rel in ipairs(files) do
    system_git({ '-C', thread.worktree, 'show', base .. ':' .. rel }, thread.root, function(out)
      local ancestor = out.code == 0 and out.stdout or nil
      local ours = Util.read_file(Util.abspath(rel, thread.root))
      if ancestor then
        -- A user deletion counts as an overlap too; so does any edit.
        if not ours or sha(ancestor) ~= sha(ours) then overlap[#overlap + 1] = rel end
      elseif ours then
        overlap[#overlap + 1] = rel
      end
      pending = pending - 1
      if pending == 0 then cb(overlap) end
    end)
  end
end

local function split_lines(text)
  if not text or text == '' then return {} end
  local lines = vim.split(text, '\n', { plain = true })
  if lines[#lines] == '' then lines[#lines] = nil end
  return lines
end

-- Build OURS/THEIRS review blocks from a per-hunk diff of before vs agent.
local function diff_blocks(bufnr, before, after)
  local a, b = split_lines(before), split_lines(after)
  local diff = (vim.text and vim.text.diff or vim.diff)
  local ok, hunks = pcall(diff, before or '', after or '', { result_type = 'indices' })
  if not ok or type(hunks) ~= 'table' then
    return { { bufnr = bufnr, start = 1, stop = math.max(1, #a), ours = a, theirs = b } }
  end
  local blocks = {}
  for _, h in ipairs(hunks) do
    local a_start, a_count, b_start, b_count = h[1], h[2], h[3], h[4]
    local ours, theirs = {}, {}
    for i = a_start, a_start + a_count - 1 do ours[#ours + 1] = a[i] or '' end
    for i = b_start, b_start + b_count - 1 do theirs[#theirs + 1] = b[i] or '' end
    -- For a pure insert, a_start is the line after which to insert (0 = before
    -- the first line). Represent it as a zero-width block: stop == start - 1.
    local start, stop
    if a_count == 0 and a_start == 0 and #a == 0 then
      -- Empty file: the buffer's single empty line is the "before" content.
      start, stop = 1, 1
    elseif a_count == 0 then
      start, stop = a_start + 1, a_start
    else
      start, stop = a_start, a_start + a_count - 1
    end
    blocks[#blocks + 1] = { bufnr = bufnr, start = start, stop = stop, ours = ours, theirs = theirs }
  end
  return blocks
end

local function present_review(root, files)
  if not session then return end
  local thread = session.thread
  local blocks = {}
  local deletions = {}
  local pending = #files
  local function done()
    unlock()
    if #blocks > 0 then
      local ok, Review = pcall(require, 't3courier.review')
      if ok then
        pcall(Review.setup)
        -- Only mark merged once every review block has been resolved, so an
        -- interrupted review can be retried with <leader>cR.
        local buffers, seen = {}, {}
        for _, block in ipairs(blocks) do
          if not seen[block.bufnr] then
            seen[block.bufnr] = true
            buffers[#buffers + 1] = block.bufnr
          end
        end
        local remaining = #buffers
        local function finish_review()
          if remaining <= 0 then return end
          remaining = remaining - 1
          if remaining > 0 then return end
          for _, b in ipairs(buffers) do Review.set_on_resolved(b, nil) end
          thread.merged = true
          thread.status = 'settled'
          State.patch_thread(thread.id, root, { merged = true, status = 'settled' })
          MCP.settle_thread(thread.id)
        end
        local shown, show_err = pcall(Review.show, blocks)
        if not shown then Notify.error('Could not open review: ' .. tostring(show_err)) end
        -- Review.show clears each buffer first, so register callbacks after it.
        for _, b in ipairs(buffers) do
          Review.set_on_resolved(b, function(bufnr, kind)
            local deleted_path = deletions[bufnr]
            if deleted_path and kind == 'theirs' then
              local ok, result = pcall(vim.fn.delete, deleted_path)
              if not ok or result ~= 0 then
                Notify.error('Could not delete ' .. deleted_path)
              elseif vim.api.nvim_buf_is_valid(bufnr) then
                pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
              end
            end
            finish_review()
          end)
        end
      end
      Notify.review(('%d changes to review · ao ours / at theirs / ac custom · co ct ce add custom'):format(#blocks))
    else
      thread.merged = true
      thread.status = 'settled'
      State.patch_thread(thread.id, root, { merged = true, status = 'settled' })
      MCP.settle_thread(thread.id)
      Notify.done(('%s merged'):format(thread.title))
    end
  end
  if pending == 0 then done() return end

  for _, rel in ipairs(files) do
    local root_path = Util.abspath(rel, root)
    local before = Util.read_file(root_path)
    local after = Util.read_file(vim.fs.joinpath(thread.worktree, rel))
    if before and after then
      local bufnr = vim.fn.bufadd(root_path)
      if not vim.api.nvim_buf_is_loaded(bufnr) then vim.fn.bufload(bufnr) end
      vim.list_extend(blocks, diff_blocks(bufnr, before, after))
    elseif before and not after then
      -- The agent deleted the file. Show it as a reviewable block; accepting
      -- THEIRS (empty) deletes the file when the block resolves.
      local bufnr = vim.fn.bufadd(root_path)
      if not vim.api.nvim_buf_is_loaded(bufnr) then vim.fn.bufload(bufnr) end
      local lines = split_lines(before)
      blocks[#blocks + 1] = { bufnr = bufnr, start = 1, stop = math.max(1, #lines), ours = lines, theirs = {} }
      deletions[bufnr] = root_path
    elseif after and not before then
      -- A new agent file has no "before" to review; take it directly.
      vim.fn.mkdir(vim.fs.dirname(root_path), 'p')
      Util.write_file(root_path, after)
    end
    pending = pending - 1
    if pending == 0 then done() end
  end
end

function M.on_settled(thread)
  if not thread.reconciling or not session then return end
  if session.thread.id ~= thread.id then return end
  local root = thread.root
  thread.reconciling = nil
  State.patch_thread(thread.id, root, { reconciling = State.UNSET })
  present_review(root, thread.agent_files or scope(thread))
end

-- Abort an in-flight rebase and restore editability (e.g. a failed send/read).
function M.abort(thread)
  if not session then return end
  if thread and thread.id ~= session.thread.id then return end
  if thread then
    thread.reconciling = nil
    State.patch_thread(thread.id, thread.root or session.thread.root, { reconciling = State.UNSET })
  end
  unlock()
end

function M.cancel(settle)
  if not session then
    Notify.error('No merge is in progress')
    return
  end
  local thread = session.thread
  M.abort(thread)
  if settle ~= false then
    thread.status = 'settled'
    State.patch_thread(thread.id, thread.root or Util.root() or vim.fn.getcwd(),
      { status = 'settled' })
    MCP.settle_thread(thread.id)
  end
  Notify.done('Merge cancelled — buffers unlocked')
end

function M.cancel_all()
  if not session then Notify.error('No merge in progress') return end
  local ok, Review = pcall(require, 't3courier.review')
  if not ok then return end
  Review.accept_all('ours')
  pcall(vim.cmd 'wa')
  M.cancel()
  Notify.done('All agent changes rejected')
end

function M.pause()
  if not session then Notify.error('No merge in progress') return end
  local ok, Review = pcall(require, 't3courier.review')
  if not ok then return end
  local thread = session.thread
  local root = thread.root or Util.root() or vim.fn.getcwd()
  local remaining = {}
  for _, bufnr in ipairs(Review.buffers_with_blocks()) do
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name ~= '' then remaining[#remaining + 1] = Util.relpath(name, root) end
  end
  Review.accept_all('ours', true)
  pcall(vim.cmd 'wa')
  thread.review_paused = true
  thread.review_remaining = remaining
  State.patch_thread(thread.id, root,
    { review_paused = true, review_remaining = remaining })
  M.cancel(false)
  Notify.done('Merge paused — the remaining changes are kept for review')
end

function M.collect(thread, cb)
  if not thread.worktree then cb({}) return end
  agent_files(thread, cb)
end

function M.start()
  if session then Notify.error('A merge is already in progress') return end
  local root = Util.root() or vim.fn.getcwd()
  local current
  for _, thread in pairs(State.threads(root)) do
    if thread.mode == 'write' and thread.worktree and thread.status == 'done' and not thread.merged
        and vim.fn.isdirectory(thread.worktree) ~= 0 then
      thread.reconciling = nil -- a reapply interrupted by a restart is stale
      State.patch_thread(thread.id, root, { reconciling = State.UNSET })
      if not current or (thread.started_at or 0) > (current.started_at or 0) then current = thread end
    end
  end
  if not current then Notify.error('No finished worktree thread to merge') return end

  if current.review_paused then
    local files = current.review_remaining or scope(current)
    current.review_paused = nil
    State.patch_thread(current.id, root, { review_paused = State.UNSET })
    Save.all(root)
    session = { thread = current, locked = lock_buffers(root, scope(current)) }
    present_review(root, files)
    return
  end

  -- Re-showing blocks over an unresolved review corrupts the buffer. Refuse
  -- until the current review is resolved.
  local review_ok, Review = pcall(require, 't3courier.review')
  if review_ok then
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == '' then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= '' and Review.count(buf) > 0
            and vim.tbl_contains(scope(current), Util.relpath(name, root)) then
          Notify.error('Resolve the current review blocks before merging again')
          return
        end
      end
    end
  end

  Save.all(root)

  session = { thread = current, locked = lock_buffers(root, scope(current)) }
  local my_session = session

  local function valid()
    return session == my_session
  end

  local function replace_card(text)
    if not valid() then return end
    if session.card_win and vim.api.nvim_win_is_valid(session.card_win) then
      vim.api.nvim_win_close(session.card_win, true)
    end
    if session.card_buf and vim.api.nvim_buf_is_valid(session.card_buf) then
      vim.api.nvim_buf_delete(session.card_buf, { force = true })
    end
    session.card_buf, session.card_win = card(current, text)
  end

  local function recover()
    if not valid() then return end
    current.reconciling = nil
    current.status = 'done'
    State.patch_thread(current.id, root, { reconciling = State.UNSET, status = 'done' })
    unlock()
    Notify.error('Rebase could not be sent — merge cancelled, try <leader>cR again')
  end

  local function ask_reapply()
    if not valid() then return end
    current.reconciling = true
    current.status = 'running'
    State.patch_thread(current.id, root, { reconciling = true, status = 'running' })
    Threads.send(current.id,
      'Your work was committed in the worktree. The user has since changed some of the same files; those current versions are now in your worktree. Please reapply your changes on top of them and resolve any overlap. Do not revert the user\'s changes.',
      { mode = 'auto', cb = function(ok) if not ok then recover() end end })
    Notify.report('agent asked to reapply changes · <leader>ca')
  end

  replace_card('checking for overlap')

  -- Only agent-touched files can overlap; a user edit to an untouched file is
  -- not a reason to ask the agent to reapply.
  agent_files(current, function(changed)
    if not valid() then return end
    current.agent_files = changed
    State.patch_thread(current.id, root, { agent_files = changed })
    if #changed == 0 then
      current.merged = true
      current.status = 'settled'
      State.patch_thread(current.id, root, { merged = true, status = 'settled' })
      MCP.settle_thread(current.id)
      unlock()
      Notify.done('nothing to merge')
      return
    end
    overlap_files(current, changed, function(overlap)
      if not valid() then return end
      if #overlap == 0 then
        present_review(root, changed)
        return
      end
      replace_card('overlap — asking agent to reapply')

      local function after_snapshot()
        if not valid() then return end
        local pending = #overlap
        for _, rel in ipairs(overlap) do
          local ours = Util.read_file(Util.abspath(rel, root))
          local to = vim.fs.joinpath(current.worktree, rel)
          if ours then
            vim.fn.mkdir(vim.fs.dirname(to), 'p')
            Util.write_file(to, ours)
          else
            pcall(vim.fn.delete, to) -- user deletion must reach the agent
          end
          pending = pending - 1
          if pending == 0 then ask_reapply() end
        end
      end

      -- Snapshot uncommitted agent work. If the agent already committed,
      -- there is nothing to stage — skip the empty commit and reapply anyway.
      git({ '-C', current.worktree, 'add', '-A' }, root, function(ok)
        if not valid() then return end
        if not ok then recover() return end
        git({ '-C', current.worktree, 'diff', '--cached', '--quiet' }, root, function(clean)
          if not valid() then return end
          if clean then after_snapshot() return end
          git({ '-C', current.worktree, '-c', 'user.name=T3 Courier',
            '-c', 'user.email=t3@local', 'commit', '-m', 't3 rebase snapshot' }, root, function(commit_ok)
            if not valid() then return end
            if not commit_ok then recover() return end
            after_snapshot()
          end)
        end)
      end)
    end)
  end)
end

return M
