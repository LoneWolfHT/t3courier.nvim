local Threads = require('t3courier.threads')
local State = require('t3courier.state')
local Util = require('t3courier.util')
local Notify = require('t3courier.notify')

local M = {}
local cache = {}

local function age(thread)
  if not thread.started_at then return '' end
  local minutes = math.max(0, math.floor((os.time() - thread.started_at) / 60))
  return minutes < 60 and (minutes .. 'm') or (math.floor(minutes / 60) .. 'h')
end

function M.open()
  cache = {}
  local ok, pickers = pcall(require, 'telescope.pickers')
  if not ok then Notify.error('telescope.nvim is required for <leader>ct') return end
  local finders = require('telescope.finders')
  local conf = require('telescope.config').values
  local previewers = require('telescope.previewers')
  local actions = require('telescope.actions')
  local action_state = require('telescope.actions.state')

  local root = Util.root() or vim.fn.getcwd()
  local entries = {}
  for id, thread in pairs(Threads.all(root)) do
    entries[#entries + 1] = {
      value = thread,
      display = ('%-42s %-10s %-8s %s'):format((thread.title or 'thread'):sub(1, 42), thread.status or '', thread.mode or '', age(thread)),
      ordinal = thread.title,
    }
  end
  if #entries == 0 then Notify.error('No T3 threads started from this project') return end

  local previewer = previewers.new_buffer_previewer {
    title = 'T3 thread',
    define_preview = function(self, entry)
      local thread = entry.value
      local bufnr = self.state.bufnr
      local function write(lines)
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
          end
        end)
      end
      write { '# ' .. thread.title, '', 'status: ' .. (thread.status or ''), 'link: ' .. (thread.link or 'n/a'), '' }
      if cache[thread.id] then
        write(cache[thread.id])
        return
      end
      if thread.reply then
        write(vim.split(thread.reply, '\n', { plain = true }))
        return
      end
      local comp = State.readonly(thread.id)
      if comp then
        local active = comp.status == 'pending' or comp.status == 'sending'
          or comp.status == 'running' or comp.status == 'settling'
        write { active and 'Waiting for this task’s answer…'
          or ('readonly · ' .. tostring(comp.status)) }
        return
      end
      Threads.read(thread.thread_id or thread.id, function(res)
        if not res then return end
        local text = Threads.reply_text(res) or vim.inspect(res)
        local lines = vim.split(text, '\n', { plain = true })
        cache[thread.id] = lines
        write(lines)
      end)
    end,
  }

  pickers.new({}, {
    prompt_title = 'T3 threads',
    finder = finders.new_table { results = entries, entry_maker = function(e) return e end },
    sorter = conf.generic_sorter {},
    previewer = previewer,
    attach_mappings = function(prompt_bufnr, map)
      actions.select_default:replace(function()
        actions.close(prompt_bufnr)
        local selection = action_state.get_selected_entry()
        if not selection then return end
        local Overlook = require('t3courier.overlook')
        Overlook.open(selection.value.id)
      end)
      return true
    end,
  }):find()
end

return M
