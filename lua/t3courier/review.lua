-- Inline, git-style review of agent changes in ordinary file buffers.
-- OURS = the version before the agent worked, THEIRS = the agent's result,
-- CUSTOM = an editable third section that can be (re)seeded from either side.

local M = {}

local ns = vim.api.nvim_create_namespace('t3courier_review')
local augroup = vim.api.nvim_create_augroup('t3courier_review', { clear = false })

local OURS = '<<<<<<< OURS'
local SEP = '======='
local THEIRS = '>>>>>>> THEIRS'
local CUSTOM = '<<<<<<< CUSTOM'
local CUSTOM_END = '>>>>>>> CUSTOM'

local by_buf = {}
local restore_markers
local snapshot_markers
local on_resolved = {}
local autocmds = {}
local marker_seq = 0

-- Generated markers carry an id so ordinary file content that happens to look
-- like a marker (e.g. a Markdown setext heading) cannot be mistaken for one.
local function same_id(a, b)
  return (a or '') == (b or '')
end

local function norm_buf(bufnr)
  if bufnr == nil or bufnr == 0 then return vim.api.nvim_get_current_buf() end
  return bufnr
end

local function valid_buf(bufnr)
  return type(bufnr) == 'number' and vim.api.nvim_buf_is_valid(bufnr)
end

local function marker_kind(line)
  local tag, id = line:match '^%s*<<<<<<<%s+(%S+)%s*(%S*)'
  if tag then
    if tag:lower() == 'ours' then return 'ours', id end
    if tag:lower() == 'custom' then return 'custom', id end
  end
  local sep, sid = line:match '^%s*(=======)%s*(%S*)'
  if sep then return 'sep', sid end
  local other, oid = line:match '^%s*>>>>>>>%s+(%S+)%s*(%S*)'
  if other then
    if other:lower() == 'theirs' or other:lower():match '^theirs%.' then return 'theirs', oid end
    if other:lower() == 'custom' then return 'custom_end', oid end
  end
  return nil
end

local function parse_conflicts(bufnr)
  local found = {}
  if not valid_buf(bufnr) then return found end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local start, sep, sid
  for i, line in ipairs(lines) do
    local kind, id = marker_kind(line)
    if kind == 'ours' then
      start, sep, sid = i, nil, id
    elseif start and not sep and kind == 'sep'
        and ((id == '' and sid == '') or same_id(id, sid)) then
      sep = i
    elseif start and sep and kind == 'theirs'
        and ((id == '' and sid == '') or same_id(id, sid)) then
      local conflict = { start = start, sep = sep, stop = i, id = sid }
      -- CUSTOM belongs only to the block whose THEIRS marker it immediately
      -- follows. Never scan into a later conflict block.
      local custom_start = i + 1
      local ck, cid
      if lines[custom_start] then ck, cid = marker_kind(lines[custom_start]) end
      if ck == 'custom' and ((cid == '' and sid == '') or same_id(cid, sid)) then
        local custom_stop
        for k = custom_start + 1, #lines do
          local kk, kid = marker_kind(lines[k])
          if kk == 'custom_end' and ((kid == '' and sid == '') or same_id(kid, sid)) then
            custom_stop = k
            break
          end
          if kk then break end -- another marker: malformed/unclosed CUSTOM
        end
        if custom_stop then
          conflict.custom_start = custom_start
          conflict.custom_stop = custom_stop
        end
      end
      found[#found + 1] = conflict
      start, sep, sid = nil, nil, nil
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

local function remove_autocmd(bufnr)
  for _, id in ipairs(autocmds[bufnr] or {}) do
    pcall(vim.api.nvim_del_autocmd, id)
  end
  autocmds[bufnr] = nil
end

local function complete(bufnr)
  local st = by_buf[bufnr]
  if not st then return false end
  remove_keymaps(bufnr, st)
  -- Keep the write guard installed: undo after resolution can restore markers.
  pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns, 0, -1)
  local kind = st.resolved_kind
  by_buf[bufnr] = nil
  local callbacks = on_resolved[bufnr] or {}
  on_resolved[bufnr] = nil
  for _, callback in ipairs(callbacks) do pcall(callback, bufnr, kind) end
  return true
end

local render

local function current_conflict(bufnr)
  local row = vim.api.nvim_win_is_valid(0) and vim.api.nvim_win_get_cursor(0)[1] or 1
  for _, c in ipairs(parse_conflicts(bufnr)) do
    if row >= c.start and row <= (c.custom_stop or c.stop) then return c end
  end
end

local function section_lines(bufnr, from, to)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local out = {}
  for i = from, to do
    if lines[i] ~= nil then out[#out + 1] = lines[i] end
  end
  return out
end

local function indent_at(bufnr, row)
  local lines = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)
  return (lines[1] or ''):match('^%s*') or ''
end

local function accept_target(bufnr, target, kind)
  if not valid_buf(bufnr) or not by_buf[bufnr] or not target then return false end
  local from, to
  if kind == 'ours' then
    from, to = target.start + 1, target.sep - 1
  elseif kind == 'theirs' then
    from, to = target.sep + 1, target.stop - 1
  else
    if not (target.custom_start and target.custom_stop) then return false end
    from, to = target.custom_start + 1, target.custom_stop - 1
  end

  local replacement = section_lines(bufnr, from, to)
  by_buf[bufnr].resolved_kind = kind
  pcall(vim.api.nvim_buf_set_lines, bufnr, target.start - 1, target.custom_stop or target.stop,
    false, replacement)
  if vim.api.nvim_get_current_buf() == bufnr and vim.api.nvim_win_is_valid(0) then
    pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, target.start), 0 })
  end
  render(bufnr)
  return true
end

-- Accept one of the three sections and remove all markers.
local function accept(kind)
  local bufnr = vim.api.nvim_get_current_buf()
  if not valid_buf(bufnr) or not by_buf[bufnr] then return end
  accept_target(bufnr, current_conflict(bufnr), kind)
end

-- Accept every block in every review buffer, even files not shown in a window.
-- With keep_pending, resolution callbacks are suppressed so the task is not
-- marked merged.
function M.accept_all(kind, keep_pending)
  local buffers = {}
  for bufnr, st in pairs(by_buf) do
    if valid_buf(bufnr) and #parse_conflicts(bufnr) > 0 then buffers[#buffers + 1] = bufnr end
  end
  table.sort(buffers)
  for _, bufnr in ipairs(buffers) do
    if keep_pending then on_resolved[bufnr] = {} end
    while true do
      local conflicts = parse_conflicts(bufnr)
      if #conflicts == 0 or not accept_target(bufnr, conflicts[1], kind) then break end
    end
  end
end

function M.buffers_with_blocks()
  local buffers = {}
  for bufnr in pairs(by_buf) do
    if valid_buf(bufnr) and #parse_conflicts(bufnr) > 0 then buffers[#buffers + 1] = bufnr end
  end
  table.sort(buffers)
  return buffers
end

-- Seed (or re-seed) CUSTOM from the *current* content of ours/theirs.
local function seed(kind)
  local bufnr = vim.api.nvim_get_current_buf()
  if not valid_buf(bufnr) or not by_buf[bufnr] then return end
  local target = current_conflict(bufnr)
  if not target then return end

  local content = {}
  if kind == 'ours' then
    content = section_lines(bufnr, target.start + 1, target.sep - 1)
  elseif kind == 'theirs' then
    content = section_lines(bufnr, target.sep + 1, target.stop - 1)
  end
  local indent = indent_at(bufnr, target.start)

  if target.custom_start and target.custom_stop then
    pcall(vim.api.nvim_buf_set_lines, bufnr, target.custom_start, target.custom_stop - 1, false, content)
    if vim.api.nvim_win_is_valid(0) then
      pcall(vim.api.nvim_win_set_cursor, 0, { target.custom_start + 1, 0 })
    end
  else
    local id = target.id or ('%d-%d'):format(vim.fn.getpid(), os.time())
    local block = { indent .. CUSTOM .. ' ' .. id }
    vim.list_extend(block, content)
    block[#block + 1] = indent .. CUSTOM_END .. ' ' .. id
    pcall(vim.api.nvim_buf_set_lines, bufnr, target.stop, target.stop, false, block)
  end
  render(bufnr)
end

local function jump(dir)
  if not vim.api.nvim_win_is_valid(0) then return end
  local current = vim.api.nvim_get_current_buf()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local targets = {}
  for bufnr in pairs(by_buf) do
    if valid_buf(bufnr) then
      local conflicts = parse_conflicts(bufnr)
      if #conflicts > 0 then targets[#targets + 1] = { bufnr = bufnr, conflicts = conflicts } end
    end
  end
  if #targets == 0 then return end
  table.sort(targets, function(a, b) return a.bufnr < b.bufnr end)

  local index = 1
  for i, target in ipairs(targets) do
    if target.bufnr == current then index = i break end
  end

  local function pick(target, from_row)
    if dir > 0 then
      for _, c in ipairs(target.conflicts) do
        if c.start > from_row then return c end
      end
      return target.conflicts[1]
    end
    for i = #target.conflicts, 1, -1 do
      local c = target.conflicts[i]
      if (c.custom_stop or c.stop) < from_row then return c end
    end
    return target.conflicts[#target.conflicts]
  end

  local target, block
  if targets[index].bufnr == current then
    block = pick(targets[index], row)
    if not block or (dir > 0 and block == targets[index].conflicts[1] and row >= targets[index].conflicts[1].start)
        or (dir < 0 and block == targets[index].conflicts[#targets[index].conflicts]
          and row <= targets[index].conflicts[#targets[index].conflicts].start) then
      index = index + dir
      if index < 1 then index = #targets elseif index > #targets then index = 1 end
      target = targets[index]
      block = dir > 0 and target.conflicts[1] or target.conflicts[#target.conflicts]
    else
      target = targets[index]
    end
  else
    target = targets[dir > 0 and 1 or #targets]
    block = dir > 0 and target.conflicts[1] or target.conflicts[#target.conflicts]
  end

  if target.bufnr ~= current then pcall(vim.api.nvim_win_set_buf, 0, target.bufnr) end
  pcall(vim.api.nvim_win_set_cursor, 0, { block.start, 0 })
  pcall(vim.cmd, 'normal! zz')
end

local function ensure_keymaps(bufnr, st)
  if st.keys then return end
  st.keys = {}
  local function add(lhs, rhs, desc)
    vim.keymap.set('n', lhs, rhs, { buffer = bufnr, silent = true, desc = desc })
    st.keys[#st.keys + 1] = lhs
  end
  add(']c', function() M.find_next() end, 'Next change')
  add('[c', function() M.find_prev() end, 'Previous change')
  add('aa', function()
    local ok, Merge = pcall(require, 't3courier.merge')
    if ok and Merge.cancel_all then Merge.cancel_all() else M.accept_all('ours') end
  end, 'Reject all agent changes')
  add('ap', function()
    local ok, Merge = pcall(require, 't3courier.merge')
    if ok and Merge.pause then Merge.pause() end
  end, 'Pause merge')
  add('co', function() seed 'ours' end, 'Add custom from ours')
  add('ct', function() seed 'theirs' end, 'Add custom from theirs')
  add('ce', function() seed 'empty' end, 'Add empty custom')
  add('ao', function() accept 'ours' end, 'Accept ours (before)')
  add('at', function() accept 'theirs' end, 'Accept theirs (agent)')
  add('ac', function() accept 'custom' end, 'Accept custom')
end

local function ensure_autocmd(bufnr)
  if autocmds[bufnr] then return end
  autocmds[bufnr] = {
    vim.api.nvim_create_autocmd('BufWritePre', {
      group = augroup,
      buffer = bufnr,
      callback = function()
        if #parse_conflicts(bufnr) == 0 then return end
        vim.notify('t3courier: resolve all changes before writing', vim.log.levels.ERROR)
        error('t3courier: write blocked by unresolved review blocks', 0)
      end,
    }),
    vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
      group = augroup,
      buffer = bufnr,
      callback = function() restore_markers(bufnr) render(bufnr) end,
    }),
    vim.api.nvim_create_autocmd('BufWipeout', {
      group = augroup,
      buffer = bufnr,
      callback = function()
        autocmds[bufnr] = nil
        on_resolved[bufnr] = nil
        by_buf[bufnr] = nil
      end,
    }),
  }
end

local function mark(bufnr, row, group)
  pcall(vim.api.nvim_buf_set_extmark, bufnr, ns, row, 0, { hl_group = group, hl_eol = true })
end

local function shade(bufnr, from, to, group)
  -- from/to are 1-based inclusive; extmark end positions are exclusive.
  pcall(vim.api.nvim_buf_set_extmark, bufnr, ns, from - 1, 0, {
    end_row = to, end_col = 0, hl_group = group, hl_eol = true, strict = false,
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
  st.markers = snapshot_markers(bufnr, conflicts)

  for _, c in ipairs(conflicts) do
    if c.sep > c.start + 1 then shade(bufnr, c.start + 1, c.sep - 1, 'T3CourierReviewOurs') end
    if c.stop > c.sep + 1 then shade(bufnr, c.sep + 1, c.stop - 1, 'T3CourierReviewTheirs') end
    if c.custom_start and c.custom_stop and c.custom_stop > c.custom_start + 1 then
      shade(bufnr, c.custom_start + 1, c.custom_stop - 1, 'T3CourierReviewCustom')
    end
    for _, row in ipairs({ c.start - 1, c.sep - 1, c.stop - 1 }) do
      mark(bufnr, row, 'T3CourierReviewMarker')
    end
    if c.custom_start then
      mark(bufnr, c.custom_start - 1, 'T3CourierReviewMarker')
      if c.custom_stop then mark(bufnr, c.custom_stop - 1, 'T3CourierReviewMarker') end
    end
  end

  ensure_keymaps(bufnr, st)
  ensure_autocmd(bufnr)
end

function M.setup()
  vim.api.nvim_set_hl(0, 'T3CourierReviewOurs', { default = true, link = 'DiffAdd' })
  vim.api.nvim_set_hl(0, 'T3CourierReviewTheirs', { default = true, link = 'DiffDelete' })
  vim.api.nvim_set_hl(0, 'T3CourierReviewCustom', { default = true, link = 'DiffChange' })
  vim.api.nvim_set_hl(0, 'T3CourierReviewMarker', { default = true, link = 'WarningMsg' })
end

function M.show(conflicts, opts)
  if type(conflicts) ~= 'table' then return end
  local groups = {}
  for _, c in ipairs(conflicts) do
    if type(c) == 'table' then
      local bufnr = norm_buf(c.bufnr)
      if valid_buf(bufnr) and type(c.start) == 'number' and type(c.stop) == 'number'
          and (c.stop >= c.start or c.stop == c.start - 1) then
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
      marker_seq = marker_seq + 1
      local id = ('%d-%d'):format(vim.fn.getpid(), marker_seq)
      local block = { indent .. OURS .. ' ' .. id }
      for _, line in ipairs(c.ours or {}) do block[#block + 1] = tostring(line) end
      block[#block + 1] = indent .. SEP .. ' ' .. id
      for _, line in ipairs(c.theirs or {}) do block[#block + 1] = tostring(line) end
      block[#block + 1] = indent .. THEIRS .. ' ' .. id
      -- CUSTOM is added only when the user chooses to seed it from a side.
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
    local rows = { c.stop, c.sep, c.start }
    if c.custom_start then rows[#rows + 1] = c.custom_start end
    if c.custom_stop then rows[#rows + 1] = c.custom_stop end
    table.sort(rows, function(a, z) return a > z end)
    for _, row in ipairs(rows) do
      pcall(vim.api.nvim_buf_set_lines, b, row - 1, row, false, {})
    end
  end
  local st = by_buf[b] or {}
  remove_keymaps(b, st)
  remove_autocmd(b)
  pcall(vim.api.nvim_buf_clear_namespace, b, ns, 0, -1)
  by_buf[b] = nil
  on_resolved[b] = nil
end

-- Marker lines must keep their exact text: parsing uses the trailing id and
-- the marker words. Snapshot them per conflict and restore edits to them.
snapshot_markers = function(bufnr, conflicts)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local markers = {}
  for _, c in ipairs(conflicts) do
    markers[c.id or ''] = {
      ours = lines[c.start],
      sep = lines[c.sep],
      theirs = lines[c.stop],
      custom = c.custom_start and lines[c.custom_start] or nil,
      custom_end = c.custom_stop and lines[c.custom_stop] or nil,
    }
  end
  return markers
end

restore_markers = function(bufnr)
  local st = by_buf[bufnr]
  if not st or not st.markers then return end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local changed = false
  -- Remove lines that look like markers but no longer parse (an edited marker).
  for i = #lines, 1, -1 do
    local line = lines[i]
    if not marker_kind(line) and line:match '^%s*[<>%=]{3,}' then
      table.remove(lines, i)
      changed = true
    end
  end
  -- Replace marker lines whose text was edited.
  for i, line in ipairs(lines) do
    local kind, id = marker_kind(line)
    if kind then
      local expected = st.markers[id or '']
      local key = (kind == 'custom_end') and 'custom_end' or kind
      if expected and expected[key] and line ~= expected[key] then
        lines[i] = expected[key]
        changed = true
      end
    end
  end
  -- Reinsert marker lines that were removed entirely.
  for id, expected in pairs(st.markers) do
    local present, positions = {}, {}
    for i, line in ipairs(lines) do
      local kind, kid = marker_kind(line)
      if kind and kid == id then
        present[line] = true
        positions[kind] = i
      end
    end
    for key, text in pairs(expected) do
      if text and not present[text] then
        local row = key == 'ours' and (positions.sep or positions.theirs or positions.custom)
          or key == 'sep' and (positions.theirs or positions.ours)
          or key == 'theirs' and (positions.custom or positions.custom_end or positions.ours)
          or key == 'custom' and (positions.custom_end or positions.theirs)
          or key == 'custom_end' and positions.custom
        if row then
          table.insert(lines, row, text)
          changed = true
        end
      end
    end
  end
  if changed then
    pcall(vim.api.nvim_buf_set_lines, bufnr, 0, -1, false, lines)
    if not st.warned then
      st.warned = true
      vim.notify('t3courier: review markers were restored', vim.log.levels.WARN)
    end
  end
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

-- Callbacks are a list per buffer, so concurrent operations on the same
-- buffer cannot overwrite each other (nil clears the list).
function M.set_on_resolved(bufnr, fn)
  if type(bufnr) ~= 'number' then return end
  if fn == nil then
    on_resolved[bufnr] = nil
  elseif type(fn) == 'function' then
    on_resolved[bufnr] = on_resolved[bufnr] or {}
    table.insert(on_resolved[bufnr], fn)
  end
end

M.setup()

return M
