local Util = require('t3courier.util')

local M = {}

local path = vim.fs.joinpath(vim.fn.stdpath 'state', 't3courier.json')
local data = { version = 1, cursors = {}, projects = {} }

local function defaults(entry)
  entry.threads = entry.threads or {}
  entry.cases = entry.cases or {}
  entry.history = entry.history or {}
  return entry
end

function M.load()
  local raw = Util.read_file(path)
  if raw then
    local ok, parsed = pcall(vim.json.decode, raw)
    if ok and type(parsed) == 'table' then
      data = parsed
      data.cursors = data.cursors or {}
      data.projects = data.projects or {}
    end
  end
  for _, entry in pairs(data.projects) do defaults(entry) end
  return data
end

function M.save()
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local tmp = path .. '.tmp'
  if not Util.write_file(tmp, vim.json.encode(data)) then return false end
  local ok = vim.uv.fs_rename(tmp, path)
  return ok or false
end

function M.path()
  return path
end

function M.all()
  return data
end

function M.project(root)
  root = root or Util.root() or vim.fn.getcwd()
  data.projects[root] = defaults(data.projects[root] or {})
  return data.projects[root]
end

function M.cursor(name)
  return data.cursors[name]
end

function M.set_cursor(name, cursor)
  if not cursor then return end
  data.cursors[name] = cursor
  M.save()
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

function M.add_case(case, root)
  local project = M.project(root)
  project.cases[case.id] = case
  M.save()
  return case
end

function M.get_case(id, root)
  return M.project(root).cases[id]
end

function M.cases(root)
  return M.project(root).cases
end

function M.archive_case(id, outcome, reason, root)
  local project = M.project(root)
  local case = project.cases[id]
  if not case then return nil end
  case.state = outcome
  case.reason = reason
  case.resolved_at = os.date('!%Y-%m-%dT%H:%M:%SZ')
  project.history[id] = case
  project.cases[id] = nil
  M.save()
  return case
end

function M.history(root)
  return M.project(root).history
end

M.load()

return M
