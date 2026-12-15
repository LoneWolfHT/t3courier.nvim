local State = require('t3courier.state')
local Notify = require('t3courier.notify')
local Util = require('t3courier.util')

local M = {}

local function run(cmd, cwd, cb)
  vim.system(cmd, { cwd = cwd, text = true }, function(out)
    if out.code ~= 0 then cb(nil, out.stderr or ('failed: ' .. table.concat(cmd, ' '))) return end
    cb(vim.trim(out.stdout or ''), nil)
  end)
end

local function hash_file(path)
  local data = Util.read_file(path)
  return data and vim.fn.sha256(data) or nil
end

local function snapshot(cwd, files, cb)
  run({ 'git', 'rev-parse', 'HEAD' }, cwd, function(head)
    run({ 'git', 'rev-parse', '--git-dir' }, cwd, function(gitdir)
    local index_path = vim.fs.joinpath(gitdir and gitdir:sub(1, 1) == '/' and gitdir or vim.fs.joinpath(cwd, gitdir or '.git'), 'index')
    local result = {
      head = head,
      index = hash_file(index_path),
      files = {},
      at = os.date('!%Y-%m-%dT%H:%M:%SZ'),
    }
    local pending = #files
    if pending == 0 then cb(result) return end
    for _, file in ipairs(files) do
      local path = vim.fs.joinpath(cwd, file)
      vim.system({ 'git', 'hash-object', '--', path }, { cwd = cwd, text = true }, function(out)
        result.files[file] = out.code == 0 and vim.trim(out.stdout) or 'missing'
        pending = pending - 1
        if pending == 0 then cb(result) end
      end)
    end
    end)
  end)
end

local function scope_files(thread, root)
  local files = {}
  for _, ref in ipairs(thread.refs or {}) do
    if ref.path and not vim.tbl_contains(files, ref.path) then files[#files + 1] = ref.path end
  end
  if #files == 0 then
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if Util.is_project_buffer(buf, root) then
        local path = Util.relpath(vim.api.nvim_buf_get_name(buf), root)
        if not vim.tbl_contains(files, path) then files[#files + 1] = path end
      end
    end
  end
  return files
end

function M.capture(id, root, cwd)
  local thread = State.thread(id, root)
  if not thread then return end
  cwd = cwd or thread.worktree or root
  local files = scope_files(thread, root)
  snapshot(cwd, files, function(baseline)
    thread.baseline = { cwd = cwd, snapshot = baseline }
    State.set_thread(id, thread, root)
  end)
end

local function signature(before, after)
  if before.head ~= after.head then
    return ('head:%s->%s'):format((before.head or '?'):sub(1, 8), (after.head or '?'):sub(1, 8))
  end
  if before.index ~= after.index then return 'index' end
  for path, hash in pairs(before.files or {}) do
    if after.files[path] ~= hash then return 'file:' .. path end
  end
  for path in pairs(after.files or {}) do
    if before.files[path] == nil then return 'file:' .. path end
  end
  return nil
end

function M.check(id, root, cb)
  local thread = State.thread(id, root)
  if not thread or not thread.baseline then if cb then cb(false) end return end
  local before = thread.baseline.snapshot
  local cwd = thread.baseline.cwd or thread.worktree or root
  local files = {}
  for path in pairs(before.files or {}) do files[#files + 1] = path end
  for path in pairs(thread.baseline.current_files or {}) do
    if not vim.tbl_contains(files, path) then files[#files + 1] = path end
  end

  snapshot(cwd, files, function(after)
    local sig = signature(before, after)
    if not sig then
      thread.baseline.checked = after
      State.set_thread(id, thread, root)
      if cb then cb(false) end
      return
    end
    local case_id = vim.fn.sha256(root .. sig):sub(1, 16)
    local project = State.project(root)
    local case = project.cases[case_id]
    if not case then
      case = {
        id = case_id,
        signature = sig,
        state = 'open',
        threads = {},
        events = {},
        baseline = before,
      }
    end
    if not vim.tbl_contains(case.threads, id) then case.threads[#case.threads + 1] = id end
    case.events[#case.events + 1] = {
      at = os.date('!%Y-%m-%dT%H:%M:%SZ'),
      thread = id,
      title = thread.title,
      current = after,
    }
    project.cases[case_id] = case
    thread.baseline.checked = after
    State.set_thread(id, thread, root)
    local count = 0
    for _, open_case in pairs(project.cases) do
      if open_case.state == 'open' then count = count + 1 end
    end
    Notify.anomaly(('%d anomalies · <leader>ta'):format(count))
    if cb then cb(true) end
  end)
end

function M.open_cases(root)
  local cases = State.cases(root)
  local count = 0
  for _, case in pairs(cases) do
    if case.state == 'open' then count = count + 1 end
  end
  return count
end

return M
