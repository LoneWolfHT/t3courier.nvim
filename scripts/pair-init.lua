-- Cross-platform, agent-assisted pairing entry point.
--
--   nvim --headless -u /path/to/t3courier.nvim/scripts/pair-init.lua
--
-- The agent only needs this one command on Windows, Linux, or macOS. The
-- script locates the plugin from its own path, mints a one-time pairing code
-- with the t3 CLI, runs the plugin's OAuth flow, and writes the credential to
-- stdpath('data')/t3courier/credentials.json. It prints only a status line:
-- PAIRED <expiry> <path>  or  FAILED <reason>.
local source = debug.getinfo(1, 'S').source
local script = source:sub(1, 1) == '@' and source:sub(2) or source
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(script)))
vim.opt.rtp:prepend(repo)

local MCP = require('t3courier.mcp')
local Pair = require('t3courier.pair')

local url = vim.env.T3_MCP_URL or 'http://127.0.0.1:3773/mcp'
local t3 = Pair.cli_path()
MCP.setup { url = url }

local done, ok, detail

local function finish(success, info)
  if success then
    print(('PAIRED %s %s'):format(info.expiresAt or '?', info.path or '?'))
  else
    print('FAILED ' .. tostring(info))
  end
  vim.cmd 'qa!'
end

local function mint(cb)
  local args = { t3, 'auth', 'pairing', 'create', '--ttl', '5m', '--json' }
  -- Windows installs the CLI as a .cmd shim, which libuv cannot spawn directly.
  if vim.fn.has 'win32' == 1 then
    table.insert(args, 1, '/c')
    table.insert(args, 1, 'cmd')
  end
  -- vim.system throws on a missing binary; turn that into a FAILED line so an
  -- agent running this script can see the reason instead of a Lua traceback.
  local started, err = pcall(vim.system, args, { text = true }, vim.schedule_wrap(function(out)
    if out.code ~= 0 then
      local why = vim.trim(out.stderr or out.stdout or '')
      if why:find('ENOENT', 1, true) or why:find('not found', 1, true) or out.code == 127 then
        cb(nil, ('T3 CLI not found at "%s" — set T3_BIN to its full path'):format(t3))
        return
      end
      cb(nil, ('t3 auth pairing create failed with "%s": %s'):format(t3, why))
      return
    end
    local decoded, data = pcall(vim.json.decode, vim.trim(out.stdout or ''))
    if not decoded or type(data) ~= 'table' or type(data.credential) ~= 'string' or data.credential == '' then
      cb(nil, 'No pairing code from t3 auth pairing create')
      return
    end
    cb(data.credential)
  end))
  if not started then
    cb(nil, ('T3 CLI could not be started at "%s": %s'):format(t3, tostring(err)))
  end
end

mint(function(code, err)
  if not code then finish(false, err) return end
  Pair.pair_with_code(code, function(success, info)
    done, ok, detail = true, success, info
  end)
end)

vim.wait(90000, function() return done end)
if not done then finish(false, 'pairing timed out') end
finish(ok, detail)
