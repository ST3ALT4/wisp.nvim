# `wisp.nvim`

Neovim as the **editor half of the [`wisp`](../wisp) CLI**.

You keep using `wisp` in a terminal: a tmux pane, or `:Wisp`. Neovim answers it:

- **It finds this Neovim.** A plain `wisp run` in any pane under your project attaches automatically. There are no flags to pass.
- **Native diff review.** Each proposed edit opens a `:diffthis` tab showing the current file against the proposal. Edit the proposal if you like, then `ga` to accept or `gr` to reject.
- **Your LSP, no duplicates.** wisp's `diagnostics` / `definition` / `references` / `hover` / `symbols` queries go through Neovim's attached clients.
- **Send code to the prompt.** `:'<,'>WispSend` types `@src/parser.rs:40-72 ` into the wisp prompt. wisp expands the mention into the snippet.
- **Statusline.** Shows `wisp ▸ edit_file`, `wisp ▸ advisor (stuck)`, `wisp ✓ 18.2 tok/s`. A `User WispEvent` autocmd is available for anything fancier.
- **Session picker.** `:WispSessions` lists past runs and opens their transcripts.
- **Inline completion.** FIM ghost text from a small local model that wisp starts on demand.

> See the main `wisp` **[User Guide](../wisp/docs/GUIDE.md)** and **[IDE Protocol](../wisp/docs/IDE_PROTOCOL.md)** for model setup and the wire contract.

## Why a terminal and not a chat sidebar

CLI-first plugins such as [sidekick.nvim](https://github.com/folke/sidekick.nvim) and claudecode.nvim keep the agent's own CLI in a terminal, and let the editor do what only an editor can: diffs, buffers, LSP, and selections. wisp.nvim follows that model.

The CLI renders the output once, in the place you already work. Neovim adds review and context instead of a second, drifting copy of the transcript.

## Requirements

- Neovim `0.12.7+`
- `wisp` on `$PATH`, or set `wisp_bin`
- `curl`, for inline completion only

## Setup (`vim.pack`)

```lua
vim.pack.add({ "https://github.com/ST3ALT4/wisp.nvim" })

require("wisp").setup({
  wisp_bin = "wisp",
  complete = { model = "fim" }, -- optional: a `models` key from ~/.config/wisp/init.lua
})

vim.keymap.set("n", "<leader>aa", "<cmd>Wisp<CR>", { desc = "Wisp terminal" })
vim.keymap.set({ "n", "x" }, "<leader>as", ":WispSend<CR>", { desc = "Send @file[:lines] to wisp" })
vim.keymap.set("n", "<leader>ah", "<cmd>WispSessions<CR>", { desc = "Wisp sessions" })
```

To add it to the statusline (lualine shown here):

```lua
lualine_x = { { function() return require("wisp").statusline() end }, "diagnostics", "filetype" }
```

For inline completion, declare a small FIM model in `~/.config/wisp/init.lua`. `preload = false` means it starts on first use, and `:checkhealth wisp` shows its state.

```lua
backends = { laptop = { kind = "llama_cpp" } },
models = {
  fim = { backend = "laptop", file = "~/models/qwen2.5-coder-1.5b-q8_0.gguf", ctx = 8192, threads = 4, preload = false },
},
```

## Commands

| Command | What it does |
| :--- | :--- |
| `:Wisp` | Toggle a terminal running your shell. It inherits `WISP_IDE_SOCKET`. |
| `:Wisp run fix the parser` | Run `wisp run -- 'fix the parser'` in that terminal. Any `wisp` subcommand works. |
| `:[range]WispSend` | Type `@file:L1-L2 ` into the wisp terminal, else the tmux pane `send.tmux_target`, else the clipboard. |
| `:WispSessions` | Pick a past run and read its transcript (`q` closes). |
| `:WispComplete [toggle\|enable\|disable\|status]` | Turn inline completion on or off. |
| `:WispDoctor` | `wisp doctor` in the terminal. |

**Diff tab:** `ga` or `:w` accepts the right side, including your edits. `gr`, `q`, or closing the tab rejects. Proposals queue up one at a time.
**Approvals** for commands use `vim.ui.select`, so they show in your picker UI.
**Completion:** `<Tab>` accepts the whole suggestion and `<S-Tab>` accepts the first line. Both keys fall through when nothing is shown.

## Options

| Option | Default | Description |
| :--- | :--- | :--- |
| `wisp_bin` | `"wisp"` | Binary name or path |
| `socket_path` | `$XDG_RUNTIME_DIR/wisp-nvim-<pid>.sock` | IDE socket |
| `auto_approve` | `false` | Apply edits and approve commands without asking |
| `auto_start_server` | `true` | Start the socket and lockfile in `setup()` |
| `lsp_timeout_ms` | `3000` | LSP query timeout |
| `on_diff_proposal` / `on_approval` | `nil` | Replace the diff tab or the approval prompt with your own function |
| `notify` | `true` | `vim.notify` when a run ends while the terminal is hidden |
| `terminal.position` / `.size` | `"bottom"` / `0.3` | `"bottom"`, `"right"`, or `"float"`; a fraction or rows/cols |
| `send.tmux_target` | `"{last}"` | `tmux send-keys -t` target |
| `complete.model` / `.url` | `nil` | FIM model key (endpoint from `wisp --json server cmd`), or an explicit URL |
| `complete.auto_start` | `true` | `wisp server start <model>` once if the server is down |
| `complete.debounce_ms`, `.n_predict`, `.t_max_predict_ms` | `150`, `128`, `500` | Request tuning |
| `complete.keys` | `{ accept = "<Tab>", accept_line = "<S-Tab>" }` | Set a key to `false` to leave it unmapped |
| `complete.filetypes_exclude` | help, git*, pickers | Also: `vim.b.wisp_complete = false` |

## Testing

```bash
nvim --clean --headless -l tests/run.lua
```
