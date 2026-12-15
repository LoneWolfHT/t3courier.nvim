local State = require('t3courier.state')
local Threads = require('t3courier.threads')
local Util = require('t3courier.util')
local Notify = require('t3courier.notify')

local M = {}

local win, bufnr, root, visible, selected = nil, nil, nil, {}, nil

local function close()
  if win and vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then vim.api.nvim_buf_delete(bufnr, { force = true }) end
  win, bufnr = nil, nil
end

local function detail(case)
  local lines = {
    '# Anomaly ' .. case.signature, '',
    'state: ' .. (case.state or 'open'),
    'threads: ' .. table.concat(case.threads or {}, ', '), '',
    'Baseline:',
    '  HEAD   ' .. tostring(case.baseline and case.baseline.head),
    '  index  ' .. tostring(case.baseline and case.baseline.index),
  }
  for path, hash in pairs(case.baseline and case.baseline.files or {}) do
    lines[#lines + 1] = ('  %s  %s'):format(path, hash:sub(1, 12))
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'Events:'
  for _, event in ipairs(case.events or {}) do
    lines[#lines + 1] = ('  %s  %s  %s'):format(event.at or '?', event.thread or '?', event.title or '')
    lines[#lines + 1] = ('    HEAD %s index %s'):format(
      tostring(event.current and event.current.head):sub(1, 12),
      tostring(event.current and event.current.index):sub(1, 12)
    )
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'i investigate · a ask agent · r rebaseline · d defer · x resolve · <CR> back'
  return lines
end

local function render_list()
  local cases = State.cases(root)
  local ids = {}
  for id, case in pairs(cases) do
    if case.state == 'open' then ids[#ids + 1] = id end
  end
  table.sort(ids)
  local lines = {
    '# T3 anomaly center', '',
    ('%d open case(s)'):format(#ids), '',
  }
  visible = {}
  if #ids == 0 then
    lines[#lines + 1] = 'No open anomalies.'
  else
    for _, id in ipairs(ids) do
      local case = cases[id]
      lines[#lines + 1] = ('[%s] %s · %d thread(s) · %d event(s)'):format(
        id, case.signature, #case.threads or 0, #case.events or 0
      )
      visible[#lines] = id
    end
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = '<CR> inspect · r rebaseline · d defer · x resolve · q close'
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
end

local function render_detail()
  local case = State.get_case(selected, root)
  if not case then selected = nil render_list() return end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, detail(case))
end

local function act(kind)
  if kind == 'back' then selected = nil render_list() return end
  local case = selected and State.get_case(selected, root)
  if not case then return end
  if kind == 'ask' then
    local report = table.concat(detail(case), '\n')
    for _, id in ipairs(case.threads or {}) do
      Threads.send(id, 'Explain what happened here. Do not change anything.\n\n' .. report, { mode = 'auto' })
    end
    Notify.report('report sent to ' .. #case.threads .. ' thread(s) · <leader>ta')
    return
  end
  if kind == 'defer' then
    State.archive_case(case.id, 'deferred', nil, root)
  else
    local reason = kind == 'rebaseline' and 'rebaselined' or 'resolved'
    State.archive_case(case.id, reason, reason, root)
    Notify.clear 'anomaly'
  end
  selected = nil
  render_list()
end

function M.open()
  root = Util.root() or vim.fn.getcwd()
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_set_current_win(win)
    return
  end
  bufnr = vim.api.nvim_create_buf(false, true)
  local width, height = math.min(110, vim.o.columns - 6), math.min(30, vim.o.lines - 6)
  win = vim.api.nvim_open_win(bufnr, true, {
    relative = 'editor', width = width, height = height,
    row = math.floor((vim.o.lines - height) / 2), col = math.floor((vim.o.columns - width) / 2),
    border = 'rounded', style = 'minimal', zindex = 50,
  })
  vim.wo[win].wrap = true
  render_list()

  vim.keymap.set('n', 'q', close, { buffer = bufnr, silent = true })
  vim.keymap.set('n', '<Esc>', close, { buffer = bufnr, silent = true })
  vim.keymap.set('n', '<CR>', function()
    if selected then act 'back' return end
    local id = visible[vim.api.nvim_win_get_cursor(win)[1]]
    if id then selected = id render_detail() end
  end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', 'i', function()
    if not selected then return end
    render_detail()
  end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', 'a', function() act 'ask' end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', 'r', function() act 'rebaseline' end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', 'd', function() act 'defer' end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', 'x', function() act 'resolve' end, { buffer = bufnr, silent = true })
end

return M
