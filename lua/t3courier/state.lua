local Util = require('t3courier.util')

local M = {}

-- Sentinel for explicit field removal: `{ field = State.UNSET }` clears a key
-- inside a patch, while a literal `nil` would be invisible to `pairs`.
M.UNSET = setmetatable({}, { __tostring = function() return 'UNSET' end })

local state_dir = vim.fn.stdpath 'state'
local path = vim.fs.joinpath(state_dir, 't3courier.json')
local lock_path = vim.fs.joinpath(state_dir, 't3courier.lock')
local data = { version = 1, cursors = {}, projects = {}, leads = {}, readonly = {},
  inputs = {}, pending_writes = {} }
local save_timer = nil
local in_transaction = false
local blocked = false

-- Concurrent Neovim instances are not supported. A second live instance is
-- refused loudly instead of silently overwriting state.
function M.blocked()
  return blocked
end
local function read_lock()
  local file = io.open(lock_path, 'r')
  if not file then return nil end
  local line = file:read '*l'
  file:close()
  return tonumber(line)
end

local function process_alive(pid)
  if not pid or pid == vim.fn.getpid() then return false end
  local ok, result = pcall(vim.uv.kill, pid, 0)
  return ok and result == 0
end

local function acquire_lock()
  vim.fn.mkdir(state_dir, 'p')
  local recover_path = lock_path .. '.recover'
  for _ = 1, 6 do
    local fd = vim.uv.fs_open(lock_path, 'wx', 384)
    if fd then
      vim.uv.fs_write(fd, tostring(vim.fn.getpid()), 0)
      vim.uv.fs_close(fd)
      pcall(vim.uv.fs_unlink, recover_path)
      return true
    end
    local pid = read_lock()
    if pid and process_alive(pid) then
      blocked = true
      vim.notify(('[T3] another Neovim instance (pid %d) owns this t3courier state; '
        .. 'this instance will not send tasks or change state'):format(pid), vim.log.levels.ERROR)
      pcall(vim.uv.fs_unlink, recover_path)
      return false
    end
    local stat = vim.uv.fs_stat(lock_path)
    if not pid and stat then
      -- Empty or corrupt lock: recover it only after it has had time to be
      -- filled in, so a creator is not racing us.
      if os.time() - (stat.mtime.sec or 0) < 5 then
        blocked = true
        vim.notify('[T3] t3courier state lock is being acquired; this instance will not change state',
          vim.log.levels.ERROR)
        return false
      end
    end
    local rstat = vim.uv.fs_stat(recover_path)
    if rstat and os.time() - (rstat.mtime.sec or 0) > 10 then
      pcall(vim.uv.fs_unlink, recover_path) -- crashed recovery claim
    end
    -- Only one instance may recover a stale lock at a time.
    local rfd = vim.uv.fs_open(recover_path, 'wx', 384)
    if rfd then
      vim.uv.fs_close(rfd)
      pid = read_lock() -- re-check after claiming recovery
      if pid and process_alive(pid) then
        pcall(vim.uv.fs_unlink, recover_path)
      else
        pcall(vim.uv.fs_rename, lock_path,
          ('%s.stale.%d.%d'):format(lock_path, pid or 0, vim.fn.getpid()))
        pcall(vim.uv.fs_unlink, recover_path)
      end
    end
  end
  blocked = true
  vim.notify('[T3] could not acquire the t3courier state lock; this instance will not change state',
    vim.log.levels.ERROR)
  return false
end

local acquired = false
function M.acquire()
  if acquired then return end
  acquired = true
  acquire_lock()
end

local function defaults(entry)
  if type(entry.threads) ~= 'table' then entry.threads = {} end
  if type(entry.readonly) ~= 'table' then entry.readonly = {} end
  -- Drop fields left behind by the removed anomaly subsystem.
  entry.cases = nil
  entry.history = nil
  for _, thread in pairs(entry.threads) do
    if type(thread) == 'table' then thread.baseline = nil end
  end
  return entry
end

function M.load()
  local raw = Util.read_file(path)
  if raw then
    local ok, parsed = pcall(vim.json.decode, raw)
    if ok and type(parsed) == 'table' then
      data = parsed
      if type(data.cursors) ~= 'table' then data.cursors = {} end
      if type(data.projects) ~= 'table' then data.projects = {} end
      if type(data.leads) ~= 'table' then data.leads = {} end
      if type(data.readonly) ~= 'table' then data.readonly = {} end
      if type(data.inputs) ~= 'table' then data.inputs = {} end
      if type(data.pending_writes) ~= 'table' then data.pending_writes = {} end
      for key, entry in pairs(data.projects) do
        if type(entry) ~= 'table' then
          data.projects[key] = nil
        else
          defaults(entry)
        end
      end
    end
  end
  return data
end

function M.save()
  M.acquire()
  if blocked then return false end
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  -- Per-process temp names avoid temp-file collisions; concurrent instances
  -- still overwrite each other's state (last writer wins).
  local tmp = ('%s.%d.tmp'):format(path, vim.fn.getpid())
  if not Util.write_file(tmp, vim.json.encode(data)) then return false end
  return vim.uv.fs_rename(tmp, path) or false
end

-- One shared mutation path: reload the file, apply the change to the current
-- snapshot, then save atomically. Nested calls reuse the outer transaction.
function M.transaction(fn)
  M.acquire()
  if blocked then return nil, false end
  if in_transaction then return fn(data) end
  in_transaction = true
  M.load()
  local ok, result = pcall(fn, data)
  local saved = true
  if ok then saved = M.save() end
  in_transaction = false
  if not ok then error(result, 0) end
  if not saved then
    pcall(vim.notify, '[T3] could not save t3courier state', vim.log.levels.ERROR, {})
  end
  return result, saved
end

local function schedule_save()
  if not save_timer then save_timer = vim.uv.new_timer() end
  save_timer:start(250, 0, vim.schedule_wrap(function()
    pcall(M.save)
  end))
end

vim.api.nvim_create_autocmd('VimLeavePre', {
  callback = function()
    if save_timer then save_timer:stop() end
    pcall(M.save)
    if read_lock() == vim.fn.getpid() then pcall(vim.uv.fs_unlink, lock_path) end
  end,
})

function M.path()
  return path
end

function M.all()
  return data
end

function M.project(root)
  root = root or Util.root() or vim.fn.getcwd()
  local entry = data.projects[root]
  if type(entry) ~= 'table' then entry = {} end
  data.projects[root] = defaults(entry)
  return data.projects[root]
end

function M.cursor(name)
  return data.cursors[name]
end

function M.set_cursor(name, cursor)
  if not cursor then return end
  M.transaction(function(d) d.cursors[name] = cursor end)
end

-- Event handlers only know the thread id; threads are stored per project root,
-- so look across projects instead of assuming the current buffer's project.
function M.find_thread(id)
  for _, project in pairs(data.projects) do
    if type(project.threads) == 'table' then
      local thread = project.threads[id]
      if thread then return thread end
    end
  end
  return nil
end

function M.thread(id, root)
  return M.project(root).threads[id]
end

function M.set_thread(id, thread, root)
  return M.transaction(function(d)
    local entry = d.projects[root]
    if type(entry) ~= 'table' then entry = defaults({}) d.projects[root] = entry end
    entry.threads[id] = thread
  end)
end

function M.remove_thread(id, root)
  M.transaction(function(d)
    local entry = d.projects[root]
    if type(entry) == 'table' then entry.threads[id] = nil end
  end)
end

function M.threads(root)
  return M.project(root).threads
end

-- Lead threads are keyed by resolved T3 project id, so tracked folders of one
-- project share a single lead. A pending record carries the owner/lease used
-- for cross-instance fencing and marker reconciliation.
function M.lead(project_id)
  return data.leads[project_id]
end

function M.set_lead(project_id, lead)
  return M.transaction(function(d) d.leads[project_id] = lead end)
end

function M.clear_lead(project_id)
  M.transaction(function(d) d.leads[project_id] = nil end)
end

function M.clear_lead_if(project_id, expected_id, expected_mode)
  return M.transaction(function(d)
    local lead = d.leads[project_id]
    if type(lead) ~= 'table' then return false end
    if expected_id and lead.id ~= expected_id then return false end
    if expected_mode and lead.runtimeMode ~= expected_mode then return false end
    d.leads[project_id] = nil
    return true
  end)
end

function M.leads()
  return data.leads
end

-- One lead thread can carry many readonly compositions; local ids are
-- independent of T3 thread ids.
function M.readonly(id)
  return data.readonly[id]
end

function M.set_readonly(id, record)
  return M.transaction(function(d) d.readonly[id] = record end)
end

function M.readonly_records()
  return data.readonly
end

function M.remove_readonly(id)
  M.transaction(function(d) d.readonly[id] = nil end)
end

function M.readonly_for_thread(thread_id)
  local found = {}
  for id, record in pairs(data.readonly) do
    if record.thread_id == thread_id then found[#found + 1] = id end
  end
  return found
end

function M.pending_writes()
  return data.pending_writes
end

function M.set_pending_write(id, record)
  return M.transaction(function(d) d.pending_writes[id] = record end)
end

function M.remove_pending_write(id)
  return M.transaction(function(d) d.pending_writes[id] = nil end)
end

-- Patch helpers fetch the current record inside the transaction instead of
-- writing a table captured before an async callback, which could clobber
-- newer fields from another handler.
function M.patch_thread(id, root, changes)
  M.transaction(function(d)
    local entry = d.projects[root]
    local thread = entry and entry.threads and entry.threads[id]
    if type(thread) ~= 'table' then return end
    for key, value in pairs(changes) do
      if value == M.UNSET then thread[key] = nil else thread[key] = value end
    end
  end)
end

function M.patch_readonly(id, changes)
  M.transaction(function(d)
    local record = d.readonly[id]
    if type(record) ~= 'table' then return end
    for key, value in pairs(changes) do
      if value == M.UNSET then record[key] = nil else record[key] = value end
    end
  end)
end

-- Conditional patch: async callbacks may only move a record out of the
-- statuses listed, never out of a terminal state set by another callback.
function M.patch_readonly_if(id, allowed, changes)
  return M.transaction(function(d)
    local record = d.readonly[id]
    if type(record) ~= 'table' then return false end
    local ok = false
    for _, status in ipairs(allowed) do
      if record.status == status then ok = true break end
    end
    if not ok then return false end
    for key, value in pairs(changes) do
      if value == M.UNSET then record[key] = nil else record[key] = value end
    end
    return true
  end)
end

function M.patch_lead(project_id, changes)
  M.transaction(function(d)
    local lead = d.leads[project_id]
    if type(lead) ~= 'table' then return end
    for key, value in pairs(changes) do
      if value == M.UNSET then lead[key] = nil else lead[key] = value end
    end
  end)
end

M.load()

return M
