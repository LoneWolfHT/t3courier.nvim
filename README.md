# t3courier.nvim

> **Notice:** This project — including the rest of this README — is vibecoded (by a closely steered AI). If you'd prefer a human rewrite, [vote for it and get notified if it gets done](https://github.com/LoneWolfHT/t3courier.nvim/issues/1#issue-7033262630).

> **Danger:** This project is experimental and not fully tested. Write tasks can overwrite files, merging can discard resolutions, and pairing stores a powerful token. Use a throwaway repo and keep backups until it has been exercised more widely.

Send code references and comments from Neovim to [T3 Code](https://t3.codes/) threads, then read the answer and bring the agent's changes back without leaving your editor.

Requires Neovim 0.12+ and T3 Code 0.1.15+ (tested with 0.1.16).

## Contents

- [At a glance](#at-a-glance)
- [Setup](#setup)
- [Pairing](#pairing)
  - [Agent-assisted pairing prompt](#agent-assisted-pairing-prompt)
- [Keymaps and commands](#keymaps-and-commands)
  - [In buffers with review blocks (no `<leader>` prefix)](#in-buffers-with-review-blocks-no-leader-prefix)
- [Composer and references](#composer-and-references)
- [Review and merge](#review-and-merge)
- [Requirements](#requirements)
- [Terms](#terms)
- [How tasks work](#how-tasks-work)
- [Projects](#projects)
- [Troubleshooting](#troubleshooting)
- [Credentials](#credentials)
- [License](#license)
- [Acknowledgements](#acknowledgements)

## At a glance

1. [Install and call `setup()`](#setup), restart Neovim once, then [pair](#pairing).
2. Open a file and press `<leader>co`. The composer opens in insert mode; type your instruction and press `<Esc>`.
3. Move back to your file and press `<leader>cv` on a selection or `<leader>cl` on a line to attach a reference.
4. Press `<leader>cr` for a question or `<leader>cw` for code changes.
5. When the task finishes, `<leader>ca` shows the answer. Press `<leader>cR` to bring a write task's changes back.

**Review/merge quick path:** switch to a real file in the project you sent from → `<leader>ca` (press `<Esc>` to close) → `<leader>cR` → `]c`/`[c` → `ao`/`at`/`ac` → `:wa` → quit. Details: [Review and merge](#review-and-merge).

## Setup

```lua
vim.g.mapleader = ' '
vim.pack.add { 'https://github.com/LoneWolfHT/t3courier.nvim' }
require('t3courier').setup()
```

```lua
{
  'LoneWolfHT/t3courier.nvim',
  dependencies = { 'nvim-telescope/telescope.nvim', 'saghen/blink.cmp' },
  config = function() require('t3courier').setup() end,
}
```

Restart Neovim once after installing. The copy-paste pairing prompt is in [Pairing](#pairing).

## Pairing

Pairing writes a token to a private credential file and does not edit your config. `:T3CourierPair` turns on keymaps immediately; the agent flow does so about two seconds later. After `:T3CourierUnpair` you can re-pair in the same session.

1. Get a one-time code from T3 Code's UI/settings, or run `t3 auth pairing create --ttl 5m --json` and copy its `credential` field.
2. Run `:T3CourierPair`.
3. Paste the code at the hidden prompt.

### Agent-assisted pairing prompt

Paste this into a T3 Code thread to pair Neovim.

> Set up t3courier.nvim for my Neovim installation. Do not print tokens or pairing codes. For each step, check the expected outcome and stop if it does not match.
> 1. Find `scripts/pair-init.lua` under my Neovim config or data directories. **Expected:** one file at that path relative to the plugin folder. If you find none or several, stop and ask me.
> 2. Show me the path and confirm it is the right Neovim install. **Expected:** my yes. If no, stop.
> 3. Check that my Neovim config calls `require('t3courier').setup()`. **Expected:** it does. If not, add it and ask me to restart Neovim if it is running.
> 4. Run `nvim --headless -u "<that path>"`. It finds T3 Code's CLI through `T3CODE_CLI_PATH` (override with `T3_BIN`); set `T3_MCP_URL` only if T3 Code uses a non-default local URL. **Expected:** a last line starting with `PAIRED` or `FAILED`. Report that line. If it says `FAILED`, stop and report the reason.

## Keymaps and commands

`<leader>ca`, `<leader>ct`, and `<leader>cR` use the current buffer's project root, or cwd for unnamed buffers — switch to a real file in the project you sent from before using them.

| Key | Action |
| --- | --- |
| `<leader>cv` | attach a visual selection |
| `<leader>cl` | attach the current line |
| `<leader>co` | open the composer in insert mode |
| `<leader>cc` | discard the draft and close its tab |
| `<leader>cw` | send the open draft as a write task, or open a write draft |
| `:T3CourierLead` | create or show this project's lead thread |
| `<leader>cr` | send the open draft as a readonly task, or open a readonly draft |
| `:w` in the composer | send the draft (asks for write/readonly if it was opened with `<leader>co`/`cv`/`cl`) |
| `<leader>ct` | pick one of this plugin's threads in this project (needs telescope) |
| `<leader>ca` | open the newest answer in this project |
| `<leader>cm` | reply in the newest thread (history above the composer) |
| `<leader>cR` | bring back the newest finished write task in this project |
| `<leader>cx` | cancel a merge that is still waiting for the agent |

In the answer window, `<Esc>` (or `q`) closes it. `<CR>` on a `path:Lx` reference opens a preview.

### In buffers with review blocks (no `<leader>` prefix)

| Key | Action |
| --- | --- |
| `]c` / `[c` | next / previous review block, across all changed files |
| `ao` / `at` / `ac` | accept OURS / THEIRS / CUSTOM |
| `aa` | reject all agent changes (accept OURS everywhere) |
| `ap` | pause the merge, keeping accepted changes |
| `co` / `ct` / `ce` | add a CUSTOM section from OURS / THEIRS / empty |

`]c`/`[c` cycle through every block in every file with changes, including files T3 changed that you never opened — those are loaded as hidden buffers and will be shown when you navigate to them. The accept/seed keys act on the block under the cursor; `aa` accepts OURS for every block and finishes the merge, while `ap` keeps what you already accepted, drops the remaining blocks, writes the files, and leaves the task pending review so a later `<leader>cR` resumes the remaining changes. Bare `a` and `c` wait for `timeoutlen`; `i`, `o`, and `O` work normally. Marker lines are restored automatically if edited. `:w` fails while any block is unresolved.

| Command | Action |
| --- | --- |
| `:T3CourierPair` | pair with a one-time code |
| `:T3CourierStatus` | show expiry, credential path, and this project's lead thread |
| `:T3CourierUnpair` | revoke the session and delete the credential |
| `:T3CourierStop` | stop notifications and automatic review updates |

`:T3CourierStop` stops only event streams; sending still starts tasks that will not receive replies or be reviewed until you restart Neovim, so do not send after Stop.

## Composer and references

The composer tab puts the source buffer on the left (50%) and the draft on the right (50%). A reply adds a thread-history pane above the draft (60% history / 40% composer). `<leader>co` opens the composer and puts you into insert mode. Attach references from the source file: `<leader>cv` on a selection (a one-line selection links to the line with its column range), `<leader>cl` on the current line. Inside the composer these keys do nothing.

With blink.cmp, completion offers `@buffer` / `@last` (source file), `@lastline` (source file at the cursor line), and paths of open project files. Typed by hand, `@this` behaves like `@lastline`; `@diagnostics` sends only the source file path; any other `@path` is sent as written. A reference ends at the next space, so write `@this .` rather than `@this.`. A lone `@` followed by a space stays as `@`; `@foo` becomes `foo`.

Sending saves modified, modifiable, non-readonly buffers under the composer's root before calling T3; a failed send leaves those files saved. Writing the focused composer with `:w` sends the draft; drafts without a chosen mode ask whether to send as write or readonly. `:wa` from another buffer does not send a draft. An empty draft opens the composer and sends nothing. Write tasks start a new thread; read-only tasks go to the project's lead thread. Press `<leader>cm` to reply in the newest thread.

## Review and merge

`<leader>cR` picks the newest launched write task in this project whose status is `done`, that has not been merged, and that has a worktree. Otherwise it reports `No finished worktree thread to merge`. It saves modified project buffers, locks the affected buffers, then:

- Files you also changed go back to the agent to reapply. Pressing `<leader>cR` again reports `A merge is already in progress`; blocks appear when the agent finishes. Answer questions in T3 Code or cancel with `<leader>cx`.
- New files are written into your checkout before you see any blocks; delete them yourself if you do not want them.
- If the agent deleted a file, the whole file is one block: `ao` keeps your copy, `at` deletes it.
- Other changed files appear as `<<<<<<< OURS <id>` / `======= <id>` / `>>>>>>> THEIRS <id>`. Every line of one block has the same id; do not edit marker lines.

**Resolving the last block marks the task merged before your accepted changes are saved.** Resolve → `:wa` while the review buffers are open → then quit. `:q!` before `:wa` loses your accepted choices and the task will not be offered again. New files and accepted deletions have already changed disk. To abandon a review, wipe the review buffers without resolving the last block, then remove any files it already copied.

Notifications do not steal focus. A `finished` message means no worktree files were found; the word `done` in a notification is not the task status `done`. Only status `done` write tasks can be merged.

## Requirements

- Neovim 0.12+; T3 Code 0.1.15+ (tested with 0.1.16).
- `curl` for T3 calls; `git` for write tasks and merging. The merge path assumes git; `.hg` checkouts are unsupported for write tasks.
- `t3` on `PATH` when pairing from Neovim. The agent-assisted flow also reads `T3CODE_CLI_PATH`, falls back to `~/.t3/bin/t3`, or accepts `T3_BIN`; see the prompt in [Pairing](#pairing).
- Optional: [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) is needed for `<leader>ct`; pressing it without telescope reports `telescope.nvim is required for <leader>ct`. [blink.cmp](https://github.com/saghen/blink.cmp) provides `@` completion. Stock Neovim shows notification text in `:messages`.

## Terms

| Term | Meaning here |
| --- | --- |
| Pairing | One-time authorization that stores a token so the plugin can call T3 Code. |
| Composer | The input buffer opened by `<leader>co` beside your source file. |
| Worktree | A separate git checkout T3 creates for a `write` task, so your main checkout stays usable. `readonly` uses no worktree. |
| Send root | The project root fixed when the composer opens. It controls which files are saved and where thread state is stored. |
| `done` / `settled` | `done` = completed successfully; write tasks with a worktree can be merged. `settled` = any other outcome and is never merged. A `readonly` task has no merge path even when `done`. |
| Review block | An inline `OURS` / `THEIRS` / `CUSTOM` hunk inserted by `<leader>cR`. `OURS` is your version before the merge; `THEIRS` is the agent's version. |

## How tasks work

- **`write`** asks T3 for an isolated git worktree. Before launch, the plugin makes a snapshot commit of every local change — staged, unstaged, and untracked — and passes it as the worktree base, so the agent starts from the current state of your project. When it finishes, `<leader>cR` brings the changes back for review.
- **`readonly`** runs as a message in the project's lead thread, with no worktree. Its result is a conversation only; there is no review step. Read-only is an instruction to the lead, not an enforced sandbox: the lead runs in your checkout with full access so it can run readonly commands without approval prompts, and it can edit files if it ignores the instruction. Those edits can be picked up by later write tasks. Use `:T3CourierLead` to see the project's lead thread.

Press `<leader>cw` / `<leader>cr` to send.

If you edit a file the agent also changes before merging, `<leader>cR` sends the file back to the agent to reapply your version and locks the affected buffers until the task finishes.

## Projects

T3 Code organizes work into projects. When you send a task, the plugin looks for the T3 project whose folder is your current checkout and creates one if none exists — you do not configure a project id.

## Troubleshooting

- **`Launch failed` mentions `invalid_mcp_credential` / expired or revoked** — get a new code and run `:T3CourierPair` again.
- **401 after pairing** — a `T3_MCP_TOKEN` or `token = ...` setting wins over the paired token; remove it and restart Neovim.
- **Curl connection error** — T3 is not running or its URL is wrong; set `url` in `setup()` or start Neovim with `T3_MCP_URL` set, then restart.
- **Agent setup reports `T3 CLI not found`** — the script reads `T3CODE_CLI_PATH` and `~/.t3/bin/t3` automatically; if the CLI is elsewhere, set `T3_BIN` to its full path or pair from Neovim with a code from T3 Code's UI/settings.
- **`<leader>ct` reports `telescope.nvim is required`** — install telescope.nvim; **no `@` completion** — install blink.cmp.
- **`No T3 threads started from this project` / `No finished worktree thread to merge`** — use a real file in the project you sent from; see [Review and merge](#review-and-merge) for other causes.
- **`another Neovim instance (pid N) owns this t3courier state`** — concurrent instances are not supported. The second instance refuses to send tasks or change state instead of overwriting the first one's state. Close the other Neovim, or run with a separate `XDG_STATE_HOME`, then restart.
- **`T3 event cursor fell behind`** — events were lost; recover in T3 Code or send the task again.

## Credentials

The paired credential is `<stdpath('data')>/t3courier/credentials.json` (mode `0600`); `:T3CourierUnpair` revokes and deletes it. Thread state is at `<stdpath('state')>/t3courier.json`.

## License

MIT — see [LICENSE](LICENSE).

## Acknowledgements

- [opencode.nvim](https://github.com/nickjvandyke/opencode.nvim) (MIT, © 2025 Nick van Dyke) — inspired the context capture and `@`-reference composer workflow.
- [avante.nvim](https://github.com/avante-corp/avante.nvim) (Apache-2.0) — inspired the inline conflict-marker review UX.
