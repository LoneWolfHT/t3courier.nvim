#!/usr/bin/env bash
# Re-exec under bash if invoked as `sh tests/run.sh` on a non-bash /bin/sh.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
# Top-level test runner for t3courier.nvim: Lua specs, fake-MCP protocol spec,
# and end-to-end specs driving the real plugin against the fake agent.
# Runs Lua specs headlessly, then the Python fake-MCP integration spec.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS="$ROOT/tests"
NVIM="${NVIM:-nvim}"
PY="${PYTHON:-python3}"
TMPROOT="${TMPDIR_ROOT:-/tmp/opencode}"

mkdir -p "$TMPROOT" || {
  printf '[FAIL] cannot create temp root %s\n' "$TMPROOT" >&2
  exit 1
}
WORK="$(mktemp -d "$TMPROOT/t3courier-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export T3COURIER_TEST_ROOT="$ROOT"
export T3COURIER_TEST_TMP="$WORK"
# Isolate state/cache files written by the plugin under test.
export XDG_STATE_HOME="$WORK/state"
export XDG_CACHE_HOME="$WORK/cache"
export XDG_DATA_HOME="$WORK/data"
mkdir -p "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"

passed=0
failed=0
skipped=0

run_lua_spec() {
  spec="$1"
  name="$(basename "$spec")"
  if [ ! -f "$spec" ]; then
    printf '[SKIP] %s (not present)\n' "$name"
    skipped=$((skipped + 1))
    return
  fi
  printf '[RUN ] %s\n' "$name"
  # A spec failure calls vim.cmd('cq'), which gives nvim a non-zero exit code.
  if "$NVIM" --headless -u NONE \
      --cmd "set rtp^=$ROOT" \
      -c "lua local ok,err=pcall(dofile,[[$spec]]); if not ok then io.stderr:write('SPEC ERROR: '..tostring(err)..'\n'); vim.cmd('cq') end" \
      -c 'qa!' >"$WORK/$name.out" 2>"$WORK/$name.err"; then
    printf '[PASS] %s\n' "$name"
    passed=$((passed + 1))
  else
    code=$?
    printf '[FAIL] %s (nvim exit %s)\n' "$name" "$code"
    cat "$WORK/$name.out" "$WORK/$name.err"
    failed=$((failed + 1))
  fi
}

run_python_spec() {
  spec="$1"
  name="$(basename "$spec")"
  if [ ! -f "$spec" ]; then
    printf '[SKIP] %s (not present)\n' "$name"
    skipped=$((skipped + 1))
    return
  fi
  printf '[RUN ] %s\n' "$name"
  if "$PY" "$spec" >"$WORK/$name.out" 2>"$WORK/$name.err"; then
    cat "$WORK/$name.out"
    printf '[PASS] %s\n' "$name"
    passed=$((passed + 1))
  else
    code=$?
    cat "$WORK/$name.out" "$WORK/$name.err"
    printf '[FAIL] %s (exit %s)\n' "$name" "$code"
    failed=$((failed + 1))
  fi
}

printf 't3courier.nvim test suite (%s)\n\n' "$ROOT"

# The two named specs first, then any additional *_spec(s).lua discovered.
for spec in "$TESTS/unit_specs.lua" "$TESTS/git_specs.lua"; do
  run_lua_spec "$spec"
  [ "$failed" -gt 0 ] && break
done

if [ "$failed" -eq 0 ]; then
  while IFS= read -r -d '' spec; do
    case "$(basename "$spec")" in
      unit_specs.lua|git_specs.lua) continue ;;
    esac
    run_lua_spec "$spec"
    [ "$failed" -gt 0 ] && break
  done < <(find "$TESTS" -maxdepth 1 -type f \( -name '*_spec.lua' -o -name '*_specs.lua' \) -print0 | sort -z)
fi

if [ "$failed" -eq 0 ]; then
  run_python_spec "$TESTS/mcp_spec.py"
fi

if [ "$failed" -eq 0 ]; then
  run_python_spec "$TESTS/concurrency_spec.py"
fi

if [ "$failed" -eq 0 ]; then
  run_python_spec "$TESTS/pair_cli_spec.py"
fi

if [ "$failed" -eq 0 ]; then
  run_python_spec "$TESTS/plugin_e2e_spec.py"
fi

printf '\nSummary: %d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
[ "$failed" -eq 0 ] || exit 1
exit 0
