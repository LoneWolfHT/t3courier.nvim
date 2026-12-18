local Util = require('t3courier.util')
local Context = require('t3courier.context')
local MCP = require('t3courier.mcp')
local State = require('t3courier.state')

local M = {}

local ns = vim.api.nvim_create_namespace('t3courier_refs')
local state = nil
local send_handler = nil
local model_hook = nil
local model_label = ''
local model_generation = 0
local sending = false
local send_generation = 0
local draft_counter = 0

function M.set_send_handler(fn) send_handler = fn end
function M.set_model_hook(fn) model_hook = fn end

local function winbar()
  return ' [T3] :w sends · cw write · cr readonly · cc discard'
    .. (model_label ~= '' and (' · model: ' .. model_label) or '') .. ' '
end

function M.set_model_info(label)
  model_label = label or ''
  if M.is_open() then vim.wo[state.win].winbar = winbar() end
end

local function fetch_model(root)
  if not model_hook then return end
  model_generation = model_generation + 1
  local generation = model_generation
  model_label = ''
  model_hook(root, function(label)
    if generation == model_generation then M.set_model_info(label) end
  end)
end
function M.is_open()
  return state ~= nil
    and vim.api.nvim_buf_is_valid(state.bufnr)
    and vim.api.nvim_win_is_valid(state.win)
end
function M.state() return state end

local function clear_marks()
  if not state then return end
  for _, ref in ipairs(state.refs) do
    if ref.mark and vim.api.nvim_buf_is_valid(ref.bufnr) then
      vim.api.nvim_buf_del_extmark(ref.bufnr, ns, ref.mark)
    end
  end
end

local function close_tab(tab, source_tab)
  if not vim.api.nvim_tabpage_is_valid(tab) then return end
  local current = vim.api.nvim_get_current_tabpage()
  if current ~= tab then vim.api.nvim_set_current_tabpage(tab) end
  local ok = pcall(vim.cmd, 'tabclose')
  if not ok then
    if current ~= tab and vim.api.nvim_tabpage_is_valid(current) then
      vim.api.nvim_set_current_tabpage(current)
    end
    return
  end
  if current ~= tab and vim.api.nvim_tabpage_is_valid(current) then
    vim.api.nvim_set_current_tabpage(current)
  elseif source_tab and vim.api.nvim_tabpage_is_valid(source_tab) then
    vim.api.nvim_set_current_tabpage(source_tab)
  end
end

local history_generation = 0

local function load_history(id, win, bufnr)
  history_generation = history_generation + 1
  local generation = history_generation
  local thread_id = id
  local comp = State.readonly(id)
  if comp then thread_id = comp.thread_id end
  if not thread_id then return end
  MCP.tool('t3_thread_read', {
    threadId = thread_id, view = 'messages', limit = 50, maxCharsPerItem = 20000,
  }, function(res, err)
    local lines = {}
    if err then
      lines = { 'Could not load thread history: ' .. tostring(err) }
    else
      local items = {}
      for _, item in ipairs(res and (res.items or res.messages) or {}) do
        if item.text and item.text ~= '' then items[#items + 1] = item end
      end
      for _, item in ipairs(vim.list_slice(items, math.max(1, #items - 11))) do
        local role = item.type == 'user_message' and 'You' or 'Agent'
        lines[#lines + 1] = ('[%s]'):format(role)
        for _, line in ipairs(vim.split(item.text, '\n', { plain = true })) do
          lines[#lines + 1] = line
        end
        lines[#lines + 1] = ''
      end
      if #lines == 0 then lines = { 'No messages yet.' } end
    end
    vim.schedule(function()
      if generation ~= history_generation then return end -- newer retarget won
      if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(bufnr) then return end
      vim.bo[bufnr].modifiable = true
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
      vim.bo[bufnr].modifiable = false
      vim.bo[bufnr].modified = false
    end)
  end)
end

local function ensure_history_pane(id)
  if not state then return end
  if state.history_win and vim.api.nvim_win_is_valid(state.history_win)
      and state.history_buf and vim.api.nvim_buf_is_valid(state.history_buf) then
    load_history(id, state.history_win, state.history_buf)
    return
  end
  local composer_win = state.win
  vim.api.nvim_set_current_win(composer_win)
  local splitbelow = vim.o.splitbelow
  vim.o.splitbelow = false
  local ok, err = pcall(vim.cmd, 'split')
  vim.o.splitbelow = splitbelow
  if not ok then error(err) end
  local history_win = vim.api.nvim_get_current_win()
  -- The split temporarily shows the draft; give it its own buffer while the
  -- composer window keeps the draft visible, so no E37/wipe can occur.
  local history_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(history_win, history_buf)
  state.composer_win = vim.fn.win_getid(vim.fn.winnr 'j')
  state.win = state.composer_win
  state.history_win = history_win
  state.history_buf = history_buf
  local usable = vim.o.lines - vim.o.cmdheight
    - ((vim.o.laststatus == 2 or vim.o.laststatus == 3) and 1 or 0)
    - (vim.o.showtabline > 0 and 1 or 0)
  vim.api.nvim_win_set_height(history_win, math.max(3, math.floor(usable * 0.6)))
  vim.bo[history_buf].buftype = 'nofile'
  vim.bo[history_buf].bufhidden = 'wipe'
  vim.bo[history_buf].filetype = 'markdown'
  vim.wo[history_win].winbar = ' [T3] thread history '
  vim.wo[history_win].spell = false
  load_history(id, history_win, history_buf)
  vim.api.nvim_set_current_win(state.win)
end

local function mark(ref)
  if not vim.api.nvim_buf_is_valid(ref.bufnr) or not ref.s then return nil end
  local label = Context.render(ref)
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, ref.bufnr, ns, ref.s - 1, 0, {
    hl_group = 'T3Reference',
    hl_eol = true,
    end_row = (ref.e or ref.s) - 1,
    virt_lines = { { { ' T3 draft · ' .. label, 'T3Reference' } } },
  })
  return ok and id or nil
end

function M.open(source_buf, mode, reply_to)
  if M.is_open() then
    vim.api.nvim_set_current_win(state.win)
    return state
  end
  if state and vim.api.nvim_buf_is_valid(state.bufnr) and not vim.api.nvim_win_is_valid(state.win) then
    clear_marks()
    state = nil
  end
  if source_buf == 0 then source_buf = vim.api.nvim_get_current_buf() end
  source_buf = source_buf and vim.api.nvim_buf_is_valid(source_buf) and source_buf or vim.api.nvim_get_current_buf()
  local root = Util.root(source_buf) or vim.fn.getcwd()

  local source_tab = vim.api.nvim_get_current_tabpage()
  vim.cmd 'tabnew'
  local tab = vim.api.nvim_get_current_tabpage()
  local left = vim.api.nvim_get_current_win()
  if vim.api.nvim_buf_is_valid(source_buf) then vim.api.nvim_win_set_buf(left, source_buf) end

  vim.cmd 'botright vsplit'
  local right = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(right, math.floor(vim.o.columns * 0.5))
  local bufnr = vim.api.nvim_create_buf(false, true)
  local composer_win, history_win, history_buf = right, nil, nil
  if reply_to then
    vim.api.nvim_win_set_buf(right, vim.api.nvim_create_buf(false, true))
    local splitbelow = vim.o.splitbelow
    vim.o.splitbelow = false -- history must be above the composer regardless of user setting
    local split_ok, split_err = pcall(vim.cmd, 'split')
    vim.o.splitbelow = splitbelow
    if not split_ok then error(split_err) end
    history_win = vim.api.nvim_get_current_win()
    history_buf = vim.api.nvim_win_get_buf(history_win)
    composer_win = vim.fn.win_getid(vim.fn.winnr 'j')
    local usable = vim.o.lines - vim.o.cmdheight
      - ((vim.o.laststatus == 2 or vim.o.laststatus == 3) and 1 or 0)
      - (vim.o.showtabline > 0 and 1 or 0)
    vim.api.nvim_win_set_height(history_win, math.max(3, math.floor(usable * 0.6)))
    vim.bo[history_buf].buftype = 'nofile'
    vim.bo[history_buf].bufhidden = 'wipe'
    vim.bo[history_buf].filetype = 'markdown'
    vim.bo[history_buf].modifiable = false
    vim.wo[history_win].winbar = ' [T3] thread history '
    vim.wo[history_win].spell = false
  end
  vim.api.nvim_win_set_buf(composer_win, bufnr)

  vim.bo[bufnr].buftype = 'acwrite'
  -- acwrite needs a buffer name for :w; BufWriteCmd sends instead of writing a file.
  draft_counter = draft_counter + 1
  local name = ('t3courier://draft-%d-%d'):format(vim.fn.getpid(), draft_counter)
  local named = pcall(vim.api.nvim_buf_set_name, bufnr, name)
  if not named then
    named = pcall(vim.api.nvim_buf_set_name, bufnr, vim.fn.tempname())
  end
  vim.bo[bufnr].bufhidden = 'wipe'
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = 'markdown'
  model_label = ''
  vim.wo[composer_win].winbar = winbar()
  vim.wo[composer_win].spell = false

  state = { bufnr = bufnr, win = composer_win, history_win = history_win,
    tab = tab, source_tab = source_tab, source_buf = source_buf, root = root,
    refs = {}, mode = mode, reply_to = reply_to, history_buf = history_buf }
  if history_buf then load_history(reply_to, history_win, history_buf) end
  vim.api.nvim_create_autocmd('BufWriteCmd', {
    buffer = bufnr,
    callback = function()
      local send_mode = state and state.mode
      -- :wa temporarily makes each written buffer current; decide in a
      -- scheduled callback, after the original window has been restored.
      vim.schedule(function()
        if not state or state.bufnr ~= bufnr then return end
        local win = state.win
        if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_get_current_win() ~= win
            or vim.api.nvim_get_current_buf() ~= bufnr then
          return -- a write from another buffer/window must not send the draft
        end
        local result = M.send(send_mode)
        if vim.api.nvim_buf_is_valid(bufnr) and result ~= nil then
          vim.bo[bufnr].modified = (result ~= true)
        end
      end)
    end,
  })
  fetch_model(root)
  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = bufnr,
    once = true,
    callback = function()
      if state and state.bufnr == bufnr then
        clear_marks()
        local tab, source_tab = state.tab, state.source_tab
        state = nil
        send_generation = send_generation + 1
        sending = false
        vim.schedule(function() close_tab(tab, source_tab) end)
      end
    end,
  })
  return state
end

function M.focus()
  if M.is_open() then vim.api.nvim_set_current_win(state.win) end
end

function M.append(ref, opts)
  opts = opts or {}
  local token = Context.token(ref)
  if token == '' then return end
  if not M.is_open() then M.open(ref and ref.bufnr) end
  local lines = vim.api.nvim_buf_get_lines(state.bufnr, 0, -1, false)
  if #lines == 1 and lines[1] == '' then
    vim.api.nvim_buf_set_lines(state.bufnr, 0, 1, false, { token })
  else
    vim.api.nvim_buf_set_lines(state.bufnr, -1, -1, false, { token })
  end
  ref.mark = mark(ref)
  state.refs[#state.refs + 1] = ref
  if opts.focus ~= false then M.focus() end
end

function M.append_text(text)
  if not M.is_open() then M.open() end
  local lines = vim.api.nvim_buf_get_lines(state.bufnr, 0, -1, false)
  if #lines == 1 and lines[1] == '' then
    vim.api.nvim_buf_set_lines(state.bufnr, 0, 1, false, { text })
  else
    vim.api.nvim_buf_set_lines(state.bufnr, -1, -1, false, { text })
  end
  M.focus()
end

function M.prompt()
  if not M.is_open() then return '' end
  local source_win
  if vim.api.nvim_tabpage_is_valid(state.tab) then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(state.tab)) do
      if vim.api.nvim_win_get_buf(win) == state.source_buf then source_win = win break end
    end
  end
  return Context.build_prompt(
    vim.api.nvim_buf_get_lines(state.bufnr, 0, -1, false), state.source_buf, state.root, source_win)
end

function M.close(bufnr, force)
  if not state or (bufnr and state.bufnr ~= bufnr) then return end
  local tab, old_buf, source_tab = state.tab, state.bufnr, state.source_tab
  if vim.api.nvim_buf_is_valid(old_buf) then
    if vim.bo[old_buf].modified and not force then return end -- keep unsent edits managed
    if not pcall(vim.api.nvim_buf_delete, old_buf, { force = force == true }) then return end
  end
  clear_marks()
  state = nil
  send_generation = send_generation + 1
  sending = false
  close_tab(tab, source_tab)
end

function M.reply(id)
  if not M.is_open() then M.open(nil, nil, id)
  elseif state then
    state.reply_to = id
    ensure_history_pane(id)
  end
  M.focus()
  return state
end

function M.send(mode)
  if not M.is_open() then M.open(nil, mode) end
  if sending then return end -- in-flight: leave the draft's modified state alone
  if not send_handler then return false end
  local prompt = M.prompt()
  if vim.trim(prompt) == '' then return false end
  local reply_to = state and state.reply_to or nil
  local bufnr = state and state.bufnr
  if not reply_to then
    mode = mode or (state and state.mode)
    if not mode then
      local choice = vim.fn.confirm('Send draft as?', '&write\n&readonly\n&Cancel', 1)
      if choice == 1 then mode = 'write'
      elseif choice == 2 then mode = 'readonly'
      else return false end
    end
  end
  local refs = state and vim.deepcopy(state.refs) or {}
  local root = state and state.root or Util.root()
  local generation = send_generation
  local was_modified = bufnr and vim.api.nvim_buf_is_valid(bufnr)
    and vim.bo[bufnr].modified or false
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    -- Treat the current draft text as sent; any later edit makes it modified
    -- again and keeps it managed on completion.
    vim.bo[bufnr].modified = false
  end
  sending = true
  local done = function(sent_ok)
    if generation ~= send_generation then return end
    sending = false
    if sent_ok == false and bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.bo[bufnr].modified = was_modified
    end
  end
  local ok, err = pcall(send_handler, mode or 'auto', prompt, refs, root, done, reply_to, bufnr)
  if not ok then
    done()
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then vim.bo[bufnr].modified = was_modified end
    vim.notify('T3 send failed: ' .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  if state and state.bufnr == bufnr and mode then state.mode = mode end
  return true
end

return M
