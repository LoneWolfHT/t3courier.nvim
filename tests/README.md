# Test harness

Everything is self-contained and uses only Python 3 stdlib, bash, `nvim`,
`git` (required by the git and write-mode specs), and `fake_mcp.py` — no installs
or external services. Temporary files live under `/tmp/opencode`.

## Run the suite

```sh
sh tests/run.sh
```

It runs `tests/unit_specs.lua` and `tests/git_specs.lua` headlessly with
`nvim --headless -u NONE`, then `tests/mcp_spec.py` (fake-MCP protocol) and
`tests/plugin_e2e_spec.py` (real plugin driven by a fake agent, both readonly and
write/worktree tasks). Failures stop the suite and
exit non-zero; the final line is a summary. Missing spec files are reported as
`[SKIP]`. Override binaries with `NVIM=...` / `PYTHON=...` and the temp root
with `TMPDIR_ROOT=...`.

## Interactive harness

```sh
sh tests/interactive.sh          # optional: append a file argument to open it
```

The script starts `fake_mcp.py`, parses its printed `MCP_URL` / token, writes a
throwaway `init.lua`, and launches Neovim with `T3_MCP_URL` / `T3_MCP_TOKEN`
exported as test overrides. The plugin has no `.env` support, and the real
credential file (`stdpath('data')/t3courier/credentials.json`) is not touched.
The fake server's stdout is mirrored to the terminal so you can see tool calls
and events live. `pair_specs.lua` covers the credential store and the OAuth
flow with `MCP.http_post` stubbed; `run.sh` isolates `XDG_DATA_HOME` for it.

In Neovim: `<leader>co`/`<leader>cv`/`<leader>cl` to compose, `<leader>cw` or
`<leader>cr` to send, then `<leader>ct`, `<leader>ca`, `<leader>cR` to inspect
and merge, and `<leader>cx` to cancel an in-progress merge.

In a **second terminal**, drive the agent side by writing to the FIFO printed
by the script (thread ids appear as `[tool] t3_thread_launch -> thr_0001`):

```sh
FIFO=/tmp/opencode/t3courier-interactive.XXXXXX/agent.in   # use the printed path

printf 'help\n' > "$FIFO"
printf 'reply thr_0001 Looks good, merged by hand.\n' > "$FIFO"
printf 'settled thr_0001 completed\n' > "$FIFO"            # emits thread.run_settled
printf 'input thr_0001\n' > "$FIFO"                        # emits thread.needs_input
printf 'worktree thr_0001 /tmp/opencode/demo-wt feature/demo\n' > "$FIFO"
printf 'error transient failure\n' > "$FIFO"               # notifications/events/error
printf 'terminate bye\n' > "$FIFO"                         # .../terminated + close
printf 'status\n' > "$FIFO"
printf 'fail http500\n' > "$FIFO"                          # malformed|truncated|drop|off
printf 'quit\n' > "$FIFO"
```

Typing Ctrl-C in Neovim (or exiting it) cleans up the server and temp dir.

## Wire format enforced by `fake_mcp.py`

The fake mirrors T3 Code 0.1.15's stateless MCP transport, so protocol
regressions surface as HTTP 400 during integration tests:

- headers on every request: `mcp-protocol-version` (matching
  `_meta["io.modelcontextprotocol/protocolVersion"]`) and `mcp-method`
  (matching the JSON-RPC method);
- `mcp-name` matching `params.name` for `tools/call` and `events/stream`;
- `params._meta` with `io.modelcontextprotocol/protocolVersion` and
  `io.modelcontextprotocol/clientCapabilities`.

SSE frames: `notifications/events/active` carries `{cursor, truncated,
heartbeatMs}`; `notifications/events/event` carries `{eventId, name, timestamp,
data, cursor}` where `data` has `threadId`/`outcome` for `thread.run_settled`
and `threadId`/`requestId`/`kind` for `thread.needs_input`. Cursors are opaque
strings, and a reconnect that supplies a previous cursor replays events after
it. `notifications/events/error` (with a nested `error` object) and
`notifications/events/terminated` are also emittable via stdin commands.
