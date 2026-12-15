local M = {}

local sticky = { input = true, anomaly = true, report = true, overlap = true, error = true }
local pending = {}
local timer = nil

local function send(kind, messages)
  local n = #messages
  local body
  if n == 1 then
    body = messages[1]
  else
    local first = messages[1]:gsub('%s*·.*$', '')
    body = first .. string.format(' (+%d more) · <leader>tt', n - 1)
  end
  local opts = { title = '[T3 ' .. kind .. ']', timeout = sticky[kind] and false or 5000 }
  if sticky[kind] then opts.replace = 't3-' .. kind end
  local level = sticky[kind] and vim.log.levels.WARN or vim.log.levels.INFO
  if kind == 'error' then level = vim.log.levels.ERROR end
  vim.notify(body, level, opts)
end

local function flush()
  timer = nil
  for kind, messages in pairs(pending) do send(kind, messages) end
  pending = {}
end

function M.notify(kind, message)
  if not message or message == '' then return end
  pending[kind] = pending[kind] or {}
  table.insert(pending[kind], message)
  if not timer then
    timer = vim.uv.new_timer()
    timer:start(150, 0, vim.schedule_wrap(flush))
  end
end

function M.done(message) M.notify('done', message) end
function M.changes(message) M.notify('changes', message) end
function M.input(message) M.notify('input', message) end
function M.anomaly(message) M.notify('anomaly', message) end
function M.report(message) M.notify('report', message) end
function M.overlap(message) M.notify('overlap', message) end
function M.error(message) M.notify('error', message) end

function M.clear(kind)
  if not sticky[kind] then return end
  vim.notify('', vim.log.levels.INFO, { title = '[T3 ' .. kind .. ']', timeout = 1, replace = 't3-' .. kind })
end

return M
