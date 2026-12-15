-- Inline, git-style conflict-marker review for ordinary file buffers.

local M = {}

local ns = vim.api.nvim_create_namespace('t3courier_review')
local augroup = vim.api.nvim_create_augroup('t3courier_review', { clear = false })

local OURS = '<<<<<<< OURS'
local SEP = '======='
local THEIRS = '>>>>>>> THEIRS'
local OURS_PAT = '^%s*<<<<<<< OURS%s*$'
local SEP_PAT = '^%s*=======%s*$'
local THEIRS_PAT = '^%s*>>>>>>> THEIRS%s*$'

local by_buf = {}
local on_resolved

local function norm_buf(bufnr)
  if bufnr == nil or bufnr == 0 then return vim.api.nvim_get_current_buf() end
  return bufnr
end

local function valid_buf(bufnr)
  return type(bufnr) == 'number' and vim.api.nvim_buf_is_valid(bufnr)
end

-- Re-read the marker triples from the buffer itself; this stays accurate when
-- the user edits the sections in place.
local function parse_conflicts(bufnr)
  local found = {}
  if not valid_buf(bufnr) then return found end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local start, sep
  for i, line in ipairs(lines) do
    if line:match(OURS_PAT) then
      start, sep = i, nil
    elseif start and not sep and line:match(SEP_PAT) then
      sep = i
    elseif start and sep and line:match(THEIRS_PAT) then
      found[#found + 1] = { start = start, sep = sep, stop = i }
      start, sep = nil, nil
    end
  end
  return found
end

local function remove_keymaps(bufnr, st)
  for _, lhs in ipairs(st.keys or {}) do
    pcall(vim.keymap.del, 'n', lhs, { buffer = bufnr })
  end
  st.keys = nil
end

local function remove_autocmd(st)
  if st.au then
    pcall(vim.api.nvim_del_autocmd, st.au)
    st.au = nil
  end
end

-- Final cleanup for a buffer with nothing left to resolve; the callback is
-- fired here so it happens exactly once per buffer.
local function complete(bufnr)
  local st = by_buf[bufnr]
  if not st then return false end
  remove_keymaps(bufnr, st)
  remove_autocmd(st)
  pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns, 0, -1)
  by_buf[bufnr] = nil
  if on_resolved then pcall(on_resolved, bufnr) end
  return true
end

local render

local function resolve(kind)
  local bufnr = vim.api.nvim_get_current_buf()
  if not valid_buf(bufnr) or not by_buf[bufnr] then return end

  local row = vim.api.nvim_win_is_valid(0) and vim.api.nvim_win_get_cursor(0)[1] or 1
  local target
  for _, c in ipairs(parse_conflicts(bufnr)) do
    if row >= c.start and row <= c.stop then target = c break end
  end
  if not target then return end

  -- 'ours' takes the lines above the separator; 'theirs' and 'custom' both
  -- keep the lines below it (the user may have edited that section already).
  local from, to
  if kind == 'ours' then
    from, to = target.start + 1, target.sep - 1
  else
    from, to = target.sep + 1, target.stop - 1
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local replacement = {}
  for i = from, to do
    if lines[i] ~= nil then replacement[#replacement + 1] = lines[i] end
  end

  pcall(vim.api.nvim_buf_set_lines, bufnr, target.start - 1, target.stop, false, replacement)
  if vim.api.nvim_win_is_valid(0) then
    pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, target.start), 0 })
  end
  render(bufnr)
end

local function jump(dir)
  local conflicts = parse_conflicts(vim.api.nvim_get_current_buf())
  if #conflicts == 0 or not vim.api.nvim_win_is_valid(0) then return end

  local row = vim.api.nvim_win_get_cursor(0)[1]
  local target
  if dir > 0 then
    for _, c in ipairs(conflicts) do
      if c.start > row then target = c break end
    end
    target = target or conflicts[1]
  else
    for i = #conflicts, 1, -1 do
      if conflicts[i].stop < row then target = conflicts[i] break end
    end
    target = target or conflicts[#conflicts]
  end

  pcall(vim.api.nvim_win_set_cursor, 0, { target.start, 0 })
  pcall(vim.cmd, 'normal! zz')
end

local function ensure_keymaps(bufnr, st)
  if st.keys then return end
  st.keys = {}
  local function add(lhs, rhs, desc)
    vim.keymap.set('n', lhs, rhs, { buffer = bufnr, silent = true, desc = desc })
    st.keys[#st.keys + 1] = lhs
  end
  add(']c', function() M.find_next() end, 'Next conflict')
  add('[c', function() M.find_prev() end, 'Previous conflict')
  add('co', function() resolve('ours') end, 'Choose ours')
  add('ct', function() resolve('theirs') end, 'Choose theirs')
  add('ce', function() resolve('custom') end, 'Custom resolution')
  add('ao', function() resolve('ours') end, 'Choose ours')
  add('at', function() resolve('theirs') end, 'Choose theirs')
  add('ac', function() resolve('custom') end, 'Custom resolution')
end

local function ensure_autocmd(bufnr, st)
  if st.au then return end
  st.au = vim.api.nvim_create_autocmd('BufWritePre', {
    group = augroup,
    buffer = bufnr,
    callback = function()
      if #parse_conflicts(bufnr) == 0 then return end
      vim.notify('t3courier: resolve all conflicts before writing', vim.log.levels.ERROR)
      error('t3courier: write blocked by unresolved conflicts', 0)
    end,
  })
end

render = function(bufnr)
  if not valid_buf(bufnr) then return end
  local conflicts = parse_conflicts(bufnr)
  pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns, 0, -1)

  if #conflicts == 0 then
    complete(bufnr)
    return
  end

  local st = by_buf[bufnr]
  if not st then
    st = {}
    by_buf[bufnr] = st
  end
  st.conflicts = conflicts

  for _, c in ipairs(conflicts) do
    if c.sep > c.start + 1 then
      pcall(vim.api.nvim_buf_set_extmark, bufnr, ns, c.start, 0, {
        end_row = c.sep - 2, end_col = 0, hl_group = 'T3CourierReviewOurs', hl_eol = true,
      })
    end
    if c.stop > c.sep + 1 then
      pcall(vim.api.nvim_buf_set_extmark, bufnr, ns, c.sep, 0, {
        end_row = c.stop - 2, end_col = 0, hl_group = 'T3CourierReviewTheirs', hl_eol = true,
      })
    end
    for _, row in ipairs({ c.start - 1, c.sep - 1, c.stop - 1 }) do
      pcall(vim.api.nvim_buf_set_extmark, bufnr, ns, row, 0, {
        hl_group = 'T3CourierReviewMarker', hl_eol = true,
      })
    end
  end

  ensure_keymaps(bufnr, st)
  ensure_autocmd(bufnr, st)
end

function M.setup(opts)
  vim.api.nvim_set_hl(0, 'T3CourierReviewOurs', { default = true, link = 'DiffAdd' })
  vim.api.nvim_set_hl(0, 'T3CourierReviewTheirs', { default = true, link = 'DiffDelete' })
  vim.api.nvim_set_hl(0, 'T3CourierReviewMarker', { default = true, link = 'WarningMsg' })
end

function M.show(conflicts, opts)
  if type(conflicts) ~= 'table' then return end
  local groups = {}
  for _, c in ipairs(conflicts) do
    if type(c) == 'table' then
      local bufnr = norm_buf(c.bufnr)
      if valid_buf(bufnr) and type(c.start) == 'number' and type(c.stop) == 'number'
          and c.stop >= c.start then
        groups[bufnr] = groups[bufnr] or {}
        groups[bufnr][#groups[bufnr] + 1] = c
      end
    end
  end

  for bufnr, list in pairs(groups) do
    M.clear(bufnr)
    -- Bottom-up insertion keeps the caller's original line numbers valid.
    table.sort(list, function(a, b) return a.start > b.start end)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    for _, c in ipairs(list) do
      local first = math.max(1, math.min(c.start, #lines + 1))
      local last = math.max(first - 1, math.min(c.stop, #lines))
      local indent = (lines[first] or ''):match('^%s*') or ''
      local block = { indent .. OURS }
      for _, line in ipairs(c.ours or {}) do block[#block + 1] = tostring(line) end
      block[#block + 1] = indent .. SEP
      for _, line in ipairs(c.theirs or {}) do block[#block + 1] = tostring(line) end
      block[#block + 1] = indent .. THEIRS
      pcall(vim.api.nvim_buf_set_lines, bufnr, first - 1, last, false, block)
    end
    render(bufnr)
  end
end

function M.clear(bufnr)
  local b = norm_buf(bufnr)
  if not valid_buf(b) then return end

  local conflicts = parse_conflicts(b)
  for i = #conflicts, 1, -1 do
    local c = conflicts[i]
    for _, row in ipairs({ c.stop, c.sep, c.start }) do
      pcall(vim.api.nvim_buf_set_lines, b, row - 1, row, false, {})
    end
  end

  local st = by_buf[b] or {}
  remove_keymaps(b, st)
  remove_autocmd(st)
  pcall(vim.api.nvim_buf_clear_namespace, b, ns, 0, -1)
  by_buf[b] = nil
end

function M.count(bufnr)
  local b = norm_buf(bufnr)
  if not valid_buf(b) then return 0 end
  return #parse_conflicts(b)
end

function M.find_next() jump(1) end

function M.find_prev() jump(-1) end

function M.finish(bufnr)
  local b = norm_buf(bufnr)
  if not valid_buf(b) then return end
  complete(b)
end

function M.set_on_resolved(fn)
  on_resolved = type(fn) == 'function' and fn or nil
end

M.setup()

return M
