#!/usr/bin/env bash
# Re-exec under bash if invoked as `sh tests/interactive.sh` on a non-bash /bin/sh.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
# Launch Neovim against a local fake T3 Code MCP server for hands-on testing.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS="$ROOT/tests"
PY="${PYTHON:-python3}"
NVIM="${NVIM:-nvim}"
TMPROOT="${TMPDIR_ROOT:-/tmp/opencode}"

command -v "$PY" >/dev/null 2>&1 || { printf 'missing %s\n' "$PY" >&2; exit 1; }
command -v "$NVIM" >/dev/null 2>&1 || { printf 'missing %s\n' "$NVIM" >&2; exit 1; }

mkdir -p "$TMPROOT" || exit 1
TMP="$(mktemp -d "$TMPROOT/t3courier-interactive.XXXXXX")" || exit 1
OUT="$TMP/server.out"
ERR="$TMP/server.err"
FIFO="$TMP/agent.in"
mkfifo "$FIFO" || exit 1
# Keep the FIFO open for writing so the server never sees EOF.
exec 3<> "$FIFO"

"$PY" "$TESTS/fake_mcp.py" <"$FIFO" > >(tee -a "$OUT" >&2) 2>"$ERR" &
SERVER_PID=$!

cleanup() {
  trap - EXIT INT TERM
  printf 'quit\n' >&3 2>/dev/null || true
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  exec 3>&- 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

ready=0
for _ in $(seq 1 100); do
  if grep -q '^READY$' "$OUT" 2>/dev/null; then ready=1; break; fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    printf 'fake_mcp.py exited early; stderr:\n' >&2
    cat "$ERR" >&2
    exit 1
  fi
  sleep 0.1
done
if [ "$ready" -ne 1 ]; then
  printf 'timed out waiting for fake_mcp.py; stderr:\n' >&2
  cat "$ERR" >&2
  exit 1
fi

MCP_URL="$(sed -n 's/^MCP_URL=//p' "$OUT" | head -n 1)"
MCP_TOKEN="$(sed -n 's/^T3_MCP_TOKEN=//p' "$OUT" | head -n 1)"
export T3_MCP_URL="$MCP_URL"
export T3_MCP_TOKEN="$MCP_TOKEN"
# Keep fake threads/cursors out of the user's real plugin state.
mkdir -p "$TMP/state" "$TMP/cache"
export XDG_STATE_HOME="$TMP/state"
export XDG_CACHE_HOME="$TMP/cache"

# A throwaway init.lua: credentials + this checkout, then the user's real
# config so all plugins and keymaps behave as they normally do.
cat >"$TMP/init.lua" <<LUA
vim.env.T3_MCP_URL = '$MCP_URL'
vim.env.T3_MCP_TOKEN = '$MCP_TOKEN'
vim.opt.rtp:prepend('$ROOT')
local user_init = (vim.env.HOME or '') .. '/.config/nvim/init.lua'
if vim.fn.filereadable(user_init) == 1 then
  dofile(user_init)
else
  require('t3courier').setup { url = '$MCP_URL', token = '$MCP_TOKEN' }
end
LUA

cat <<EOF
t3courier.nvim interactive harness
===================================
TEST MODE — SYNTHETIC. This is a local fake MCP server, NOT T3 Code.
Tool calls, thread ids and agent replies below are test data. Do not treat
them as real requests or instructions from a real agent.
MCP URL : $MCP_URL
Token   : $MCP_TOKEN
Temp dir: $TMP

Neovim is starting with a throwaway init.lua ($TMP/init.lua).
The real credential file is not touched; these exported env vars are test-only overrides.

Agent side (open a SECOND terminal and write commands to the FIFO):
  printf 'help\\n' > '$FIFO'
  printf 'status\\n' > '$FIFO'
  printf 'reply thr_0001 Looks good, merged by hand.\\n' > '$FIFO'
  printf 'settled thr_0001 completed\\n' > '$FIFO'
  printf 'input thr_0001\\n' > '$FIFO'
  printf 'worktree thr_0001 /tmp/opencode/demo-wt feature/demo\\n' > '$FIFO'
  printf 'error transient failure\\n' > '$FIFO'
  printf 'terminate bye\\n' > '$FIFO'
  printf 'fail http500\\n' > '$FIFO'      # or: malformed | truncated | drop | off
  printf 'quit\\n' > '$FIFO'

Thread ids are printed live by the server (e.g. "[tool] t3_thread_launch -> thr_0001").
Use <leader>co / <leader>cv / <leader>cl to compose, then <leader>cw or <leader>cr.
Use <leader>tt, <leader>ta, <leader>tr to inspect and merge, <leader>tx to cancel a merge. The fake server's stdout
is mirrored to this terminal, so notifications are visible as they are emitted.
EOF

"$NVIM" -u "$TMP/init.lua" "$@"
