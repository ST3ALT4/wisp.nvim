# wisp.nvim

[`wisp`](../wisp) as an assistant beside your code in Neovim (`>= 0.12`): a chat sidebar, quick questions at the cursor, and edits reviewed in the real buffer. For long hands-off agent runs, use wisp's own terminal UI.

```
┌ code ─────────────────────────────┬ wisp ✓ done   35b-a3b +asst ─┐
│ fn parse() {                      │ › fix the off-by-one         │
│   for i in 0..=n {   ┌ ask wisp ─┐│   ▸ 3 tools · edited (za)    │
│                      │ why <=?   ││ Fixed it: the loop ran one   │
│                      └ parse.rs ─┘│ past the end …               │
│ (edits are reviewed right here)   ├──────────────────────────────┤
│                                   │ ❯ ctx: ⌁ parse.rs:42  ⏎ send │
└───────────────────────────────────┴──────────────────────────────┘
```

- **Sidebar, not a takeover.** The chat sits on the right and your code keeps its full height. `ui.position = "left"` or `"bottom"` if you prefer.
- **Ask at the cursor.** `:Wisp ask` (or `keys.ask`, also in visual mode) opens a one-line box under the cursor; the answer streams into the sidebar and your cursor never leaves the code.
- **Context comes along.** Focusing the prompt attaches the current file as a soft chip (`⌁ parse.rs:42`); `:'<,'>Wisp` attaches a selection. `<M-x>` drops them.
- **One continuing chat.** Follow-ups see earlier turns. `/new` starts over.
- **Quiet transcript.** Each turn is your prompt, one folded line of what the agent did (`za` for details), and the answer.
- **Inline review.** Edits appear in the real buffer; `ga` accepts a hunk, `gr` rejects it, `]c`/`[c` move.
- **Switch models per chat.** `:Wisp model main 27b` unloads the old model, loads the new one, and starts the next turn from a summary of the chat.
- **An assistant that thinks or works.** `:Wisp assistant worker` lets main hand tasks to a faster model; `thinker` makes it a bigger model main asks for advice.
- **wisp sees your editor.** The code window's file, cursor, selection, diagnostics, and LSP answers go to wisp without extra servers.

## Setup

```lua
vim.pack.add({ "https://github.com/ST3ALT4/wisp.nvim" })
require("wisp").setup({
  keys = { toggle = "<leader>aa", ask = "<leader>ak" },
  -- ui = { position = "right", width = 0.38 },
})
```

Then `:checkhealth wisp`, and `:help wisp`.

## Use

| | |
|---|---|
| `:Wisp` | toggle the sidebar |
| `:Wisp ask` · `:'<,'>Wisp ask` | quick question at the cursor |
| `:Wisp fix the tests` | send a prompt |
| `:'<,'>Wisp` | attach the selection |
| `:Wisp model [main\|assistant] [model\|-]` | switch a role's model |
| `:Wisp assistant [thinker\|worker\|-]` | how the assistant works |
| `:Wisp new` · `stop` · `compact` | chat control |
| `:Wisp config [edit]` · `doctor` | what wisp uses · checks |

The same commands work in the prompt as `/model`, `/new`, …

In the prompt, `⏎` sends, `<C-j>` adds a line, `↑`/`↓` recall earlier prompts, `@` completes files (`@buffer`, `@diagnostics` too), and `/` completes commands.
