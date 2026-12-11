# wisp.nvim

A chat with [`wisp`](../wisp) in a panel along the bottom of Neovim (`>= 0.12`).

```
┌ code ──────────────────────────────────────────────────────┐
│ fn parse() { ... }          (edits are reviewed right here) │
├ wisp ● done        main 35b-a3b · assistant 9b (worker) ───┤
│ › fix the off-by-one in parse()                             │
│   ▸ 3 tools · edited parse.rs · assistant ×1 ✓   (za)       │
│ Fixed it: the loop ran one past the end …                   │
├─────────────────────────────────────────────────────────────┤
│ ❯ @src/lib.rs why does…           ctx: parse.rs:10-20       │
└─────────────────────────────────────────────────────────────┘
```

- **One continuing chat.** Follow-ups see earlier turns. `/new` starts over.
- **Quiet transcript.** Each turn is your prompt, one folded line of what the agent did (`za` for details), and the answer.
- **Inline review.** Edits appear in the real buffer; `ga` accepts a hunk, `gr` rejects it, `]c`/`[c` move.
- **Switch models per chat.** `:Wisp model main 27b` unloads the old model, loads the new one, and starts the next turn from a summary of the chat.
- **An assistant that thinks or works.** `:Wisp assistant worker` lets main hand tasks to a faster model; `thinker` makes it a bigger model main asks for advice.
- **wisp sees your editor.** The code window's file, cursor, selection, diagnostics, and LSP answers go to wisp without extra servers.

## Setup

```lua
vim.pack.add({ "https://github.com/ST3ALT4/wisp.nvim" })
require("wisp").setup({ keys = { toggle = "<leader>aa" } })
```

Then `:checkhealth wisp`, and `:help wisp`.

## Use

| | |
|---|---|
| `:Wisp` | toggle the panel |
| `:Wisp fix the tests` | send a prompt |
| `:'<,'>Wisp` | attach the selection |
| `:Wisp model [main\|assistant] [model\|-]` | switch a role's model |
| `:Wisp assistant thinker\|worker\|-` | how the assistant works |
| `:Wisp new` · `stop` · `compact` | chat control |
| `:Wisp config [edit]` · `doctor` | what wisp uses · checks |

The same commands work in the prompt as `/model`, `/new`, …

In the prompt, `⏎` sends, `<C-j>` adds a line, `↑`/`↓` recall earlier prompts, `@` completes files (`@buffer`, `@diagnostics` too), and `/` completes commands.
