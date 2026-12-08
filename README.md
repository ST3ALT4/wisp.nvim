# `wisp.nvim`

Standalone Neovim client plugin for [`wisp`](../wisp) communicating over `wisp-ide`'s universal NDJSON Unix Domain Socket (`--ide-socket`).

## Features

- Exposes Neovim's active buffer, cursor, visual selection, and `vim.diagnostic` snapshot to `wisp`.
- Routes `lsp_query` (`diagnostics`, `definition`, `references`, `hover`, `symbols`) through Neovim's attached `vim.lsp` clients—no duplicate LSP processes.
- Handles interactive diff proposals (`on_diff_proposal`), shell/command confirmations (`on_approval`), and automatic `:checktime` buffer reloads.
- Streams `:WispRun <prompt>` and `:WispAsk <prompt>` output into a scratch split buffer.

## Setup (`lazy.nvim`)

```lua
{
  dir = "~/projects/wisp.nvim",
  config = function()
    require("wisp").setup({
      wisp_bin = "wisp",
    })
  end,
}
```

## Commands

- `:WispRun [prompt]` — Run `wisp run` attached to the active buffer and Neovim's LSP/IDE socket.
- `:WispAsk [prompt]` — Run a quick single-turn `wisp ask`.
- `:WispDoctor` — Check host hardware & backend health.
- `:WispStop` — Stop the active `wisp` job.
- `:WispSocket` — Show the active `--ide-socket` path.
