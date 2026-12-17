-- Headless specs for the credential store and the OAuth pairing flow.
-- Run via tests/run.sh; no real T3 Code server or network is used.
local root = assert(os.getenv('T3COURIER_TEST_ROOT'), 'T3COURIER_TEST_ROOT is not set')
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path

local function check(cond, msg)
  if not cond then error(msg, 2) end
end

local Credentials = require('t3courier.credentials')
local MCP = require('t3courier.mcp')
local Pair = require('t3courier.pair')

-- The agent-facing entry point must parse (it is the one thing agents run).
check(loadfile(root .. '/scripts/pair-init.lua'), 'scripts/pair-init.lua does not parse')

-- Agent setup often runs with the T3 CLI off PATH. Explicit overrides win,
-- then T3 Code's exported path, then PATH, then the user-level install.
local saved_bin, saved_cli, saved_path, saved_home =
  vim.env.T3_BIN, vim.env.T3CODE_CLI_PATH, vim.env.PATH, vim.env.HOME
local function restore_env()
  vim.env.T3_BIN, vim.env.T3CODE_CLI_PATH, vim.env.PATH, vim.env.HOME =
    saved_bin, saved_cli, saved_path, saved_home
end
vim.env.T3_BIN = '/opt/override/t3'
vim.env.T3CODE_CLI_PATH = '/from/t3code/t3'
check(Pair.cli_path() == '/opt/override/t3', 'T3_BIN must win over T3CODE_CLI_PATH')
vim.env.T3_BIN = nil
check(Pair.cli_path() == '/from/t3code/t3', 'T3CODE_CLI_PATH must be used when set')
vim.env.T3CODE_CLI_PATH = nil
vim.env.PATH = ''
local fake_home = root .. '/fake-home'
vim.env.HOME = fake_home
vim.fn.mkdir(fake_home .. '/.t3/bin', 'p')
local shim = io.open(fake_home .. '/.t3/bin/t3', 'w')
assert(shim); shim:write('#!/bin/sh\n'); shim:close()
check(Pair.cli_path() == fake_home .. '/.t3/bin/t3',
  'fallback to ~/.t3/bin/t3 failed: ' .. tostring(Pair.cli_path()))
os.remove(fake_home .. '/.t3/bin/t3')
vim.fn.delete(fake_home, 'rf')
check(Pair.cli_path() == 't3', 'bare t3 should remain the final fallback')
restore_env()
print('pair_specs: cli discovery ok')

-- RFC 7636 Appendix B vector: the PKCE challenge must be SHA256 + base64url.
check(
  Pair.pkce_challenge('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk')
    == 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
  'PKCE challenge mismatch'
)

-- The credential file is private, atomic, and never exposes the token via info().
pcall(Credentials.delete)
local creds = {
  url = 'http://127.0.0.1:3773/mcp',
  token = 'token-file-only',
  access = 'full-access',
  issuedAt = '2026-12-16T00:00:00Z',
  expiresAt = '2027-01-15T00:00:00Z',
}
local ok, err = Credentials.write(creds)
check(ok, 'credentials write failed: ' .. tostring(err))
local st = vim.uv.fs_stat(Credentials.path())
check(st ~= nil, 'credential file missing')
check(st.mode % 512 == 384, ('credential file must be 0600, got %o'):format(st.mode % 512))
check(Credentials.read().token == 'token-file-only', 'credentials read failed')
check(Credentials.info().token == nil, 'info() leaked the token')
check(Credentials.info().expiresAt == creds.expiresAt, 'info() lost expiry')
check(Credentials.delete(), 'credentials delete failed')
check(Credentials.read() == nil, 'credentials still present after delete')

-- setup() picks the token up from the file without an env var or setup option.
local ok2, werr = Credentials.write(creds)
check(ok2, 'credentials rewrite failed: ' .. tostring(werr))
MCP.setup({})
check(MCP.configured(), 'setup() did not load credentials from disk')
check(MCP.access() == 'full-access', 'setup() did not load the access level')

-- Full pairing flow with the HTTP layer stubbed out: DCR, approval, exchange.
local calls = {}
local real_post = MCP.http_post
MCP.http_post = function(url, body, content_type, cb)
  calls[#calls + 1] = { url = url, body = body, content_type = content_type }
  if url:match('/oauth/mcp/register$') then
    check(content_type == 'application/json', 'DCR must be JSON')
    cb(vim.json.encode { client_id = 'client-under-test' })
  elseif url:match('/oauth/mcp/decision$') then
    local req = vim.json.decode(body)
    check(req.decision._tag == 'pairing-code', 'decision is not a pairing code')
    check(req.decision.access == 'full-access', 'wrong access level in decision')
    check(req.decision.code == 'PAIR-CODE', 'pairing code was not forwarded')
    check(req.authorization.code_challenge_method == 'S256', 'PKCE method missing')
    check(req.authorization.resource == creds.url, 'resource must be the MCP URL')
    cb(vim.json.encode { redirectTo = 'http://127.0.0.1:1/callback?code=AUTH%2DCODE&state=s' })
  elseif url:match('/oauth/mcp/token$') then
    check(content_type == 'application/x-www-form-urlencoded', 'token request must be a form')
    check(body:find('code_verifier=', 1, true) ~= nil, 'token request lacks the PKCE verifier')
    check(body:find('code=AUTH', 1, true) ~= nil, 'auth code was not forwarded to the token endpoint')
    cb(vim.json.encode { access_token = 'token-from-oauth', expires_in = 2592000, scope = 'orchestration:read' })
  elseif url:match('/oauth/mcp/revoke$') then
    cb('')
  else
    cb(nil, 'unexpected endpoint: ' .. url)
  end
end

local done, paired, detail
Pair.pair_with_code('PAIR-CODE', function(success, info)
  done, paired, detail = true, success, info
end)
check(done, 'pairing callback never fired')
check(paired, 'pairing failed: ' .. tostring(detail))
check(#calls == 3, ('expected 3 HTTP calls, got %d'):format(#calls))
check(detail.access == 'full-access', 'status lost the access level')
check(Credentials.read().token == 'token-from-oauth', 'new token was not persisted')
check(MCP.configured(), 'running Neovim did not pick up the new token')

-- Unpair revokes and removes the file; there is no leftover credential.
local unpaired
Pair.unpair(function(success) unpaired = success end)
check(unpaired, 'unpair failed')
check(Credentials.read() == nil, 'credential file survived unpair')
MCP.http_post = real_post

-- Bad input never reaches the network.
local rejected = false
Pair.pair_with_code('', function(success) rejected = not success end)
check(rejected, 'empty pairing code should be rejected')

-- An agent pairing from another process needs no Neovim restart: the plugin
-- notices the credential file and activates itself.
pcall(Credentials.delete)
MCP.clear_credentials()
local Courier = require('t3courier')
Courier.setup()
check(not Courier.is_ready(), 'plugin should start unpaired')
local okw, werr2 = Credentials.write(creds)
check(okw, 'watch test write failed: ' .. tostring(werr2))
check(vim.wait(6000, function() return Courier.is_ready() end, 50), 'pairing file was not picked up live')
check(MCP.configured(), 'live pickup did not configure MCP')
pcall(Credentials.delete)
MCP.clear_credentials()
print('pair_specs: credentials, OAuth flow, and live pickup OK')
