local MCP = require('t3courier.mcp')
local Credentials = require('t3courier.credentials')
local Util = require('t3courier.util')

local M = {}

-- The plugin has no user-selectable access levels: pairing always requests
-- the same level, and task behaviour is decided by write vs readonly mode.
local ACCESS = 'full-access'

local function b64url(raw)
  return (vim.base64.encode(raw):gsub('+', '-'):gsub('/', '_'):gsub('=+$', ''))
end

-- T3 Code exports T3CODE_CLI_PATH to its agents, but the CLI is often not on
-- PATH. Prefer an explicit override, then that path, then PATH, then the usual
-- user-level install location.
function M.cli_path()
  local explicit = vim.env.T3_BIN or vim.env.T3CODE_CLI_PATH
  if explicit and explicit ~= '' then return explicit end
  if vim.fn.executable('t3') == 1 then return 't3' end
  local home = vim.env.HOME
  if home then
    local candidate = vim.fs.joinpath(home, '.t3', 'bin', 't3')
    if vim.fn.executable(candidate) == 1 or vim.uv.fs_stat(candidate) then return candidate end
  end
  return 't3'
end

function M.pkce_challenge(verifier)
  local hex = Util.sha256(verifier)
  local raw = hex:gsub('%x%x', function(h) return string.char(tonumber(h, 16)) end)
  return b64url(raw)
end

local function endpoints()
  local resource = MCP.url()
  local base = resource:gsub('/mcp/?$', '')
  return {
    register = base .. '/oauth/mcp/register',
    decision = base .. '/oauth/mcp/decision',
    token = base .. '/oauth/mcp/token',
    revoke = base .. '/oauth/mcp/revoke',
    resource = resource,
  }
end

local function parse(body, label)
  local ok, obj = pcall(vim.json.decode, body)
  if not ok or type(obj) ~= 'table' then
    return nil, ('Invalid response from %s: %s'):format(label, vim.trim(body or ''):sub(1, 200))
  end
  return obj
end

local function form_encode(tbl)
  local parts = {}
  for _, key in ipairs(vim.tbl_keys(tbl)) do
    parts[#parts + 1] = key .. '=' .. vim.uri_encode(tostring(tbl[key]))
  end
  return table.concat(parts, '&')
end

-- The full official flow: stateless DCR, PKCE, a one-time pairing code as the
-- approval decision, then an authorization-code exchange. No browser and no
-- loopback listener are needed because we read `redirectTo` directly rather
-- than following the redirect. Only the resulting token is persisted.
function M.pair_with_code(code, cb)
  code = vim.trim(tostring(code or ''))
  if code == '' then cb(false, 'No pairing code') return end

  local ep = endpoints()
  local verifier = b64url(vim.uv.random(32))
  local state = b64url(vim.uv.random(16))
  local redirect = ('http://127.0.0.1:%d/callback'):format(40000 + (vim.fn.getpid() % 20000))
  local client_id

  local function exchange(auth_code)
    local body = form_encode {
      grant_type = 'authorization_code',
      code = auth_code,
      redirect_uri = redirect,
      client_id = client_id,
      code_verifier = verifier,
      resource = ep.resource,
    }
    MCP.http_post(ep.token, body, 'application/x-www-form-urlencoded', function(tbody, terr)
      if terr then cb(false, 'Token exchange failed: ' .. terr) return end
      local tok, err = parse(tbody, 'token endpoint')
      if not tok then cb(false, err) return end
      if type(tok.access_token) ~= 'string' or tok.access_token == '' then
        cb(false, 'Token response had no access_token')
        return
      end
      local now = os.time()
      local expires = now + (tonumber(tok.expires_in) or 30 * 86400)
      local creds = {
        url = ep.resource,
        token = tok.access_token,
        access = ACCESS,
        issuedAt = os.date('!%Y-%m-%dT%H:%M:%SZ', now),
        expiresAt = os.date('!%Y-%m-%dT%H:%M:%SZ', expires),
        clientId = client_id,
        scope = tok.scope,
      }
      local ok, werr = Credentials.write(creds)
      if not ok then cb(false, 'Could not save credentials: ' .. tostring(werr)) return end
      MCP.set_credentials(creds)
      cb(true, Credentials.info(creds))
    end)
  end

  local function decide()
    local payload = {
      authorization = {
        response_type = 'code',
        client_id = client_id,
        redirect_uri = redirect,
        code_challenge = M.pkce_challenge(verifier),
        code_challenge_method = 'S256',
        state = state,
        resource = ep.resource,
      },
      decision = { _tag = 'pairing-code', access = ACCESS, code = code },
    }
    MCP.http_post(ep.decision, vim.json.encode(payload), 'application/json', function(dbody, derr)
      if derr then cb(false, 'Pairing approval failed: ' .. derr) return end
      local decision, err = parse(dbody, 'approval endpoint')
      if not decision then cb(false, err) return end
      local auth_code = tostring(decision.redirectTo or ''):match('[?&]code=([^&]+)')
      if not auth_code then cb(false, 'Approval response had no authorization code') return end
      exchange(vim.uri_decode(auth_code))
    end)
  end

  MCP.http_post(ep.register, vim.json.encode {
    client_name = 't3courier.nvim',
    redirect_uris = { redirect },
  }, 'application/json', function(rbody, rerr)
    if rerr then cb(false, 'Client registration failed: ' .. rerr) return end
    local reg, err = parse(rbody, 'registration endpoint')
    if not reg then cb(false, err) return end
    if type(reg.client_id) ~= 'string' or reg.client_id == '' then
      cb(false, 'Registration response had no client_id')
      return
    end
    client_id = reg.client_id
    decide()
  end)
end

function M.pair(cb)
  local ok, code = pcall(vim.fn.inputsecret, 'T3 pairing code: ')
  pcall(vim.cmd, 'echo')
  if not ok or not code or vim.trim(code) == '' then
    cb(false, 'Cancelled')
    return
  end
  M.pair_with_code(code, cb)
end

function M.status()
  return Credentials.info()
end

function M.unpair(cb)
  local creds = Credentials.read()
  local function done(ok, detail)
    MCP.clear_credentials()
    pcall(Credentials.delete)
    MCP.stop()
    cb(ok, detail)
  end
  if not creds or not creds.token then done(true, 'Not paired') return end
  local ep = endpoints()
  MCP.http_post(ep.revoke, form_encode {
    token = creds.token,
    token_type_hint = 'access_token',
  }, 'application/x-www-form-urlencoded', function(_, err)
    if err then
      done(false, 'Revoke failed: ' .. err .. ' (local credentials removed)')
    else
      done(true, 'Pairing revoked')
    end
  end)
end

return M
