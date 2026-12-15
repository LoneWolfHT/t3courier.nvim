local State = require('t3courier.state')
local Threads = require('t3courier.threads')
local Notify = require('t3courier.notify')
local Util = require('t3courier.util')
local Save = require('t3courier.save')

local M = {}

local session = nil

local function git(args, cwd, cb, stdin)
  vim.system(vim.list_extend({ 'git' }, args), { cwd = cwd, text = true, stdin = stdin }, function(out)
    cb(out.code == 0, vim.trim(out.stdout or ''), out.stderr or '')
  end)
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
  local lines = { ' T3: rebasing', '', ' ' .. thread.title, ' ' .. text, '', ' edits locked until done' }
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

local function parse_conflicts(root, files)
  local conflicts = {}
  for _, rel in ipairs(files) do
    local abs = Util.abspath(rel, root)
    local data = Util.read_file(abs)
    if data then
      local lines = vim.split(data, '\n', { plain = true })
      local i = 1
      while i <= #lines do
        if lines[i]:match '^<<<<<<< OURS' then
          local start = i
          local mid, finish
          for j = i + 1, #lines do
            if lines[j]:match '^=======' and not mid then mid = j end
            if lines[j]:match '^>>>>>>> THEIRS' then finish = j break end
          end
          if mid and finish then
            local ours, theirs = {}, {}
            for j = start + 1, mid - 1 do ours[#ours + 1] = lines[j] end
            for j = mid + 1, finish - 1 do theirs[#theirs + 1] = lines[j] end
            local bufnr = vim.fn.bufadd(abs)
            if not vim.api.nvim_buf_is_loaded(bufnr) then vim.fn.bufload(bufnr) end
            conflicts[#conflicts + 1] = { bufnr = bufnr, start = start, stop = finish, ours = ours, theirs = theirs }
            i = finish
          end
        end
        i = i + 1
      end
    end
  end
  return conflicts
end

local function finish_merge(root, files)
  if not session then return end
  unlock()
  vim.cmd 'silent! checktime'
  local conflicts = parse_conflicts(root, files)
  if #conflicts > 0 then
    if pcall(require, 't3courier.review') then
      local Review = require('t3courier.review')
      pcall(Review.setup)
      pcall(Review.show, conflicts)
    end
    Notify.overlap(('%d conflicts to resolve · ]c'):format(#conflicts))
  end
end

function M.on_settled(thread)
  if not thread.reconciling or not session then return end
  local root = thread.root
  local files = scope(thread)
  local worktree = thread.worktree
  for _, rel in ipairs(files) do
    local from = vim.fs.joinpath(worktree, rel)
    local data = Util.read_file(from)
    if data then
      local to = Util.abspath(rel, root)
      vim.fn.mkdir(vim.fs.dirname(to), 'p')
      Util.write_file(to, data)
    end
  end
  thread.reconciling = nil
  thread.status = 'done'
  State.set_thread(thread.id, thread, root)
  finish_merge(root, files)
end

function M.collect(thread, cb)
  if not thread.worktree then cb({}) return end
  git({ '-C', thread.worktree, 'diff', '--name-only' }, thread.root, function(ok, out)
    local files = {}
    if ok then
      for line in (out .. '\n'):gmatch '[^\n]+\n' do
        local path = vim.trim(line)
        if path ~= '' then files[#files + 1] = path end
      end
    end
    cb(files)
  end)
end

function M.start()
  if session then Notify.error('A merge is already in progress') return end
  local root = Util.root() or vim.fn.getcwd()
  local current
  for _, thread in pairs(State.threads(root)) do
    if thread.mode == 'write' and thread.worktree and thread.status ~= 'settled' then
      if not current or (thread.started_at or 0) > (current.started_at or 0) then current = thread end
    end
  end
  if not current then Notify.error('No finished worktree thread to merge') return end
  if not current.worktree or vim.fn.isdirectory(current.worktree) == 0 then
    Notify.error('The thread worktree is missing') return
  end

  Save.all(root)
  local files = scope(current)
  local locked = lock_buffers(root, files)
  session = { thread = current, locked = locked }

  local overlap = false
  for _, path in ipairs(current.agent_files or {}) do
    if vim.tbl_contains(current.user_files or {}, path) then overlap = true end
  end
  session.card_buf, session.card_win = card(current, overlap and 'overlap — asking agent to reapply' or 'applying changes')

  if overlap then
    git({ '-C', current.worktree, 'add', '-A' }, root, function(ok)
      if not ok then unlock() Notify.error('Could not snapshot agent work') return end
      git({ '-C', current.worktree, '-c', 'user.name=T3 Courier', '-c', 'user.email=t3@local', 'commit', '-m', 't3 rebase snapshot' }, root, function()
        for _, rel in ipairs(files) do
          local data = Util.read_file(Util.abspath(rel, root))
          if data then
            local to = vim.fs.joinpath(current.worktree, rel)
            vim.fn.mkdir(vim.fs.dirname(to), 'p')
            Util.write_file(to, data)
          end
        end
        current.reconciling = true
        current.notified = nil
        State.set_thread(current.id, current, root)
        Threads.send(current.id,
          'Your work was committed in the worktree. The user has since changed some of the same files; those current versions are now in your worktree. Please reapply your changes on top of them and resolve any overlap. Do not revert the user\'s changes.',
          { mode = 'auto' })
        Notify.report('agent asked to reapply changes · <leader>to')
      end)
    end)
  else
    git({ '-C', current.worktree, 'diff', '--binary' }, root, function(ok, patch, err)
      if not ok then unlock() Notify.error('Could not read agent diff: ' .. err) return end
      if patch == '' then unlock() Notify.done('nothing to merge') return end
      git({ 'apply', '--3way', '--whitespace=nowarn' }, root, function(applied, _, apply_err)
        if not applied then
          unlock()
          Notify.error('Merge failed: ' .. apply_err)
          return
        end
        finish_merge(root, files)
      end, patch)
    end)
  end
end

return M
