local M = {}

local sticky = { input = true, report = true, overlap = true, error = true }
local hints = {
  input = '<leader>ca', report = '<leader>ca',
  overlap = '<leader>cR', review = ']c', changes = '<leader>ca',
}
local pending = {}
local timer = nil
-- Real notification ids returned by the active vim.notify handler. nvim-notify
-- requires replace to be an existing numeric id, never a made-up string key.
local ids = {}

local function send(kind, messages)
  local n = #messages
  local body
  if n == 1 then
    body = messages[1]
  else
    local first = messages[1]:gsub('%s*·.*$', '')
    local hint = hints[kind]
    body = first .. string.format(' (+%d more)%s', n - 1, hint and (' · ' .. hint) or '')
  end
  local opts = { title = '[T3 ' .. kind .. ']', timeout = sticky[kind] and false or 5000 }
  if sticky[kind] then opts.replace = ids[kind] end
  local level = sticky[kind] and vim.log.levels.WARN or vim.log.levels.INFO
  if kind == 'error' then level = vim.log.levels.ERROR end
  local result = vim.notify(body, level, opts)
  if sticky[kind] then
    -- nvim-notify returns { id = number }; other handlers may return the id
    -- directly. Reset to nil when the handler did not accept the notify, so a
    -- later send never reuses a stale id.
    local new_id = type(result) == 'table' and type(result.id) == 'number' and result.id
      or type(result) == 'number' and result
      or nil
    ids[kind] = new_id
  end
end

local function flush()
  local spent = timer
  timer = nil
  if spent then pcall(function() spent:close() end) end
  local batch = pending
  pending = {} -- survive notifications queued reentrantly while sending
  for kind, messages in pairs(batch) do send(kind, messages) end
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
function M.report(message) M.notify('report', message) end
function M.overlap(message) M.notify('overlap', message) end
function M.review(message) M.notify('review', message) end
function M.error(message) M.notify('error', message) end

function M.debug()
  local out = {}
  for kind, id in pairs(ids) do
    out[#out + 1] = ('%s=%s'):format(kind, tostring(id))
  end
  return { ids = out, pending = vim.deepcopy(pending), timer = timer ~= nil }
end

function M.clear(kind)
  if not sticky[kind] or not ids[kind] then return end
  local result = vim.notify('', vim.log.levels.INFO,
    { title = '[T3 ' .. kind .. ']', timeout = 1, replace = ids[kind] })
  ids[kind] = type(result) == 'table' and type(result.id) == 'number' and result.id
    or type(result) == 'number' and result
    or nil
end

return M
