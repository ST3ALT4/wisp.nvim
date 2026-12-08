# `wisp.nvim`

Neovim `>= 0.12` client plugin for [`wisp`](../wisp) communicating over `wisp-ide`'s NDJSON Unix Domain Socket (`--ide-socket`).

## Requirements

- Neovim `0.12.7+` (tested on `0.12.7`)
- `wisp` CLI on `$PATH` (or set `wisp_bin`)

## Features

- **Docked Agent Sidebar (`:WispToggle`)**: Markdown transcript (`wisp://chat`) with live spinner status winbar, collapsible thinking blocks (`zt`), live tool & edit cards, telemetry footers, and a multi-line prompt box (`wisp://prompt`).
- **Interactive Floating Review Modals**: Unified hunk diff preview (`DiffAdd` / `DiffDelete`) and command approval prompts (`[a]` apply/approve, `[d]` deny) without blocking Neovim.
- **Zero-Duplicate LSP Bridge**: Exposes active buffer, cursor, visual selection, `vim.diagnostic`, and `vim.lsp` queries (`diagnostics`, `definition`, `references`, `hover`, `symbols`) via Neovim's attached clients.
- **Automatic Reloading**: Applies buffer hunks cleanly and handles `:checktime` reloads.

## Setup (`vim.pack`)

Add `wisp.nvim` in your Neovim `init.lua` using the built-in package manager (`vim.pack`):

```lua
vim.pack.add({
  "https://github.com/ST3ALT4/wisp.nvim",
  -- Or local git repository:
  -- "file:///home/ani/projects/wisp.nvim",
})

-- Optional: setup() is not required; defaults work out of the box,
-- or configure via `vim.g.wisp = { ... }`.
require("wisp").setup({
  wisp_bin = "wisp",
})
```

Run `:checkhealth wisp` to verify Neovim `0.12+`, `wisp_bin`, socket directory, and attached LSP clients, and `:help wisp` for full documentation.

## Commands

- `:WispToggle` — Toggle the docked `wisp` sidebar (supports Visual range to attach selection).
- `:WispRun [prompt]` — Run `wisp run` attached to the active buffer and Neovim's IDE socket.
- `:WispAsk [prompt]` — Run a quick single-turn `wisp ask`.
- `:WispDoctor` — Run `wisp doctor` hardware & backend diagnostics in the sidebar.
- `:WispStop` — Stop the active `wisp` job.
- `:WispClear` — Clear the `wisp://chat` transcript.
- `:WispSocket` — Ensure and display the active `--ide-socket` path.

## Keymaps (Sidebar & Modals)

- **`wisp://chat`**: `i`/`a` focus prompt · `zt` toggle thinking · `]]`/`[[` jump turns · `gf` open file · `<C-c>` stop · `q` hide
- **`wisp://prompt`**: `<CR>` (Normal) or `<C-s>`/`<M-CR>` (Insert) send · `<Tab>` (Normal) toggle `run`/`ask` · `<C-c>` stop · `q` hide
- **Diff / Approval float**: `a`/`y`/`<CR>` apply/approve · `d`/`n`/`q`/`<Esc>` deny · `j`/`k` scroll
