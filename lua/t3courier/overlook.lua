local Threads = require('t3courier.threads')
local State = require('t3courier.state')
local Util = require('t3courier.util')
local Notify = require('t3courier.notify')

local M = {}

local function floating(lines, opts)
  opts = opts or {}
  local width = math.min(vim.o.columns - 6, opts.width or 100)
  local height = math.min(vim.o.lines - 4, opts.height or math.max(8, #lines + 2))
  local row = math.max(1, math.floor((vim.o.lines - height) / 2) - (opts.row_offset or 0))
  local col = math.floor((vim.o.columns - width) / 2) + (opts.col_offset or 0)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].bufhidden = 'wipe'
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  local win = vim.api.nvim_open_win(bufnr, true, {
    relative = 'editor', width = width, height = height, row = row, col = col,
    border = 'rounded', style = 'minimal', zindex = 50,
  })
  vim.wo[win].wrap = true
  vim.wo[win].spell = false
  return bufnr, win
end

local function close(bufnr, win)
  if win and vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then vim.api.nvim_buf_delete(bufnr, { force = true }) end
end

local function open_file(path, line, root)
  local abs = Util.abspath(path, root)
  local data = Util.read_file(abs)
  if not data then Notify.error('Cannot read ' .. path) return end
  local lines = vim.split(data, '\n', { plain = true })
  if lines[#lines] == '' then lines[#lines] = nil end
  local bufnr, win = floating(lines, { width = 100, height = math.min(35, #lines + 2), col_offset = 3, row_offset = 2 })
  local ft = vim.filetype.match { filename = abs }
  if ft then vim.bo[bufnr].filetype = ft end
  -- Keep this a scratch buffer; naming it to a real file raises E95 when that
  -- file is already open in another buffer.
  vim.b[bufnr].t3_path = abs
  vim.bo[bufnr].modifiable = false
  vim.api.nvim_win_set_cursor(win, { math.min(line, math.max(1, #lines)), 0 })
  vim.keymap.set('n', 'q', function() close(bufnr, win) end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', '<Esc>', function() close(bufnr, win) end, { buffer = bufnr, silent = true })
end

local function reference_under_cursor(bufnr)
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  for pos, path, start, finish in line:gmatch('()([%w_%.%/%-]+):L(%d+)(%-L%d+)?') do
    local last_pos = pos + #path + 2 + #start + (finish and #finish or 0) - 1
    if col >= pos and col <= last_pos then
      local last = finish and tonumber(finish:match '%d+') or tonumber(start)
      return path, tonumber(start), last
    end
  end
  return nil
end

function M.open(id)
  local root = Util.root() or vim.fn.getcwd()
  local thread = id and State.thread(id, root) or nil
  if not thread then
    local threads = Threads.all(root)
    local newest
    for _, candidate in pairs(threads) do
      if not (State.readonly(candidate.id) and State.readonly(candidate.id).superseded_by) then
        if not newest or (candidate.started_at or 0) > (newest.started_at or 0) then newest = candidate end
      end
    end
    thread = newest
  end
  if not thread then Notify.error('No T3 threads started from this project') return end

  local body = thread.reply or ''
  local lines = {}
  if body ~= '' then
    lines = vim.split(body, '\n', { plain = true })
  else
    lines = {
      '# ' .. thread.title, '',
      'status: ' .. (thread.status or 'unknown'),
      'link: ' .. (thread.link or 'n/a'), '',
      'The agent has not replied yet.',
    }
  end
  local comp = State.readonly(thread.id)
  local active = comp and (comp.status == 'pending' or comp.status == 'sending'
    or comp.status == 'running' or comp.status == 'settling')
  local waiting = not thread.reply and active
  if waiting then lines = { 'Waiting for this task’s answer…' }
  elseif not thread.reply and comp then
    lines = { 'readonly · ' .. tostring(comp.status),
      comp.reason and ('reason: ' .. tostring(comp.reason)) or '' }
  end
  local bufnr, win = floating(lines)
  vim.bo[bufnr].filetype = 'markdown'
  vim.bo[bufnr].modifiable = false
  vim.keymap.set('n', 'q', function() close(bufnr, win) end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', '<Esc>', function() close(bufnr, win) end, { buffer = bufnr, silent = true })
  vim.keymap.set('n', '<CR>', function()
    local path, line = reference_under_cursor(bufnr)
    if path then open_file(path, line or 1, thread.root or root) end
  end, { buffer = bufnr, silent = true, desc = 'Open referenced file' })

  if not thread.reply and comp then
    -- Already rendered above; do not re-read the shared lead thread.
  elseif not thread.reply then
    Threads.read(thread.thread_id or thread.id, function(res, err)
      if err or not res then return end
      local text = Threads.reply_text(res)
      if not text then return end
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(bufnr) then
          vim.bo[bufnr].modifiable = true
          vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text, '\n', { plain = true }))
          vim.bo[bufnr].modifiable = false
          State.patch_thread(thread.id, thread.root or root, { reply = text })
          thread.reply = text
        end
      end)
    end)
  end
end

return M
