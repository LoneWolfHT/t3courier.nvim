# t3courier.nvim

> **Notice:** This project — including the rest of this README — is vibecoded (by a closely steered AI). If you'd prefer a human rewrite, [vote for it and get notified if it gets done](https://github.com/LoneWolfHT/t3courier.nvim/issues/1#issue-7033262630).

Send code selections and comments from Neovim to [T3 Code](https://t3.codes/) threads, then review and merge the agent's work without leaving your editor.

> Pending testing — implemented, but not yet exercised against a real T3 Code server. The keymaps and on-disk state format may still change.

Write tasks run in a T3 Code worktree, so you can keep editing and saving in your main checkout while the agent works. Readonly tasks run in the current checkout. Prompts contain only file paths (`path:Lx-Ly`), never copies of the code — the agent reads the files itself and uses your comment to decide what matters.

## Requirements

- Neovim 0.12+ (`vim.pack`, `vim.system`, `vim.diff`)
- T3 Code with MCP enabled, plus a pairing URL and token from Settings → Sharing & access
- `curl` and `git`
- [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) — thread picker (`<leader>tt`)
- [blink.cmp](https://github.com/saghen/blink.cmp) — `@`-reference completion in the composer

## Setup

The plugin never configures itself — your Neovim config decides whether to load it. Call `setup()` once:

```lua
-- vim.pack
vim.pack.add { 'https://github.com/LoneWolfHT/t3courier.nvim' }
require('t3courier').setup()
```

```lua
-- lazy.nvim
{
  'LoneWolfHT/t3courier.nvim',
  dependencies = { 'nvim-telescope/telescope.nvim', 'saghen/blink.cmp' },
  config = function() require('t3courier').setup() end,
}
```

To disable the plugin, simply don't call `setup()`. You can pass credentials explicitly instead of using `.env`:

```lua
require('t3courier').setup {
  url = 'https://<environment-address>/mcp',
  token = '<pairing token>',
  project_id = '<optional project id>',
}
```

### Credentials

Neovim does not load `.env` files by itself, so the plugin reads one from your Neovim config directory at startup:

```dotenv
T3_MCP_URL=https://<environment-address>/mcp
T3_MCP_TOKEN=<pairing token>
# T3_PROJECT_ID=<optional project id>
```

Copy the MCP URL from **Settings → Sharing & access → MCP URL** in T3 Code, and create a pairing token there (or with `t3 auth pairing create`). Keep the `.env` file out of version control — this config's `.gitignore` already ignores it.

You can also export the variables in your shell before starting Neovim, or set `vim.env.T3_MCP_URL` and `vim.env.T3_MCP_TOKEN` in `init.lua`. The config in this repo calls `setup()` only when both variables are present; if `setup()` is called without them, it shows an error notification and installs no keymaps.

State — thread registry, worktree baselines, the MCP event cursor, and anomaly cases — lives in `~/.local/state/nvim/t3courier.json`.

## Keymaps

| Key | Action |
| --- | --- |
| `<leader>cv` | stage a visual selection in the composer |
| `<leader>cl` | reference the line under the cursor in the composer |
| `<leader>co` | open/focus the composer |
| `<leader>cc` | discard the draft and close its tab |
| `<leader>cw` | send as a write task (new worktree) |
| `<leader>cr` | send as a readonly task (current checkout) |
| `<leader>tt` | thread picker (Telescope) |
| `<leader>to` | overlook: read the agent's answer |
| `<leader>ta` | anomaly center |
| `<leader>tr` | merge / port back agent changes |

The composer opens in a new tab with the source file on the left and the composer on the right. Additions are appended to the end of the buffer, and `@`-references complete via blink.cmp. Modified project buffers are saved before a prompt is sent.

## Review

Thread completions arrive over T3's MCP Events stream, not by polling. Notifications label their kind explicitly: `[T3 done]`, `[T3 changes]`, `[T3 input]`, `[T3 anomaly]`, `[T3 report]`, `[T3 overlap]`; they never steal focus.

Merging saves and locks the in-scope buffers, applies non-overlapping changes directly, and asks the agent to reapply its work on top of yours when changes overlap. Conflicts appear inline as `<<<<<<< OURS` / `=======` / `>>>>>>> THEIRS` blocks, navigable with `]c` / `[c` and resolved per conflict with `ao` / `at` / `ac` or `co` / `ct` / `ce`.

## License

MIT — see [LICENSE](LICENSE).

## Acknowledgements

- [opencode.nvim](https://github.com/nickjvandyke/opencode.nvim) (MIT, © 2025 Nick van Dyke) — inspired the context capture and `@`-reference composer workflow.
- [avante.nvim](https://github.com/avante-corp/avante.nvim) (Apache-2.0) — inspired the inline conflict-marker review UX.
