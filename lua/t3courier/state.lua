local Util = require('t3courier.util')

local M = {}

local state_dir = vim.fn.stdpath 'state'
local path = vim.fs.joinpath(state_dir, 't3courier.json')
local lock_path = vim.fs.joinpath(state_dir, 't3courier.lock')
local data = { version = 1, cursors = {}, projects = {} }
local save_timer = nil

-- Warn when another live Neovim instance owns this state file. This is a
-- warning only: state is still last-writer-wins.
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

local function write_lock()
  vim.fn.mkdir(state_dir, 'p')
  local file = io.open(lock_path, 'w')
  if not file then return end
  file:write(tostring(vim.fn.getpid()))
  file:close()
end

local other_pid = read_lock()
if process_alive(other_pid) then
  vim.notify(('[T3] another Neovim instance (pid %d) is using t3courier state; '
    .. 'changes may be overwritten'):format(other_pid), vim.log.levels.WARN)
end
write_lock()

local function defaults(entry)
  if type(entry.threads) ~= 'table' then entry.threads = {} end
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
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  -- Per-process temp names avoid temp-file collisions; concurrent instances
  -- still overwrite each other's state (last writer wins).
  local tmp = ('%s.%d.tmp'):format(path, vim.fn.getpid())
  if not Util.write_file(tmp, vim.json.encode(data)) then return false end
  return vim.uv.fs_rename(tmp, path) or false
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
  data.cursors[name] = cursor
  schedule_save()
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
  M.project(root).threads[id] = thread
  M.save()
end

function M.remove_thread(id, root)
  M.project(root).threads[id] = nil
  M.save()
end

function M.threads(root)
  return M.project(root).threads
end

M.load()

return M
