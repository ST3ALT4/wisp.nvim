--- Options for wisp.nvim: defaults, `vim.g.wisp`, and `setup()` merged once.
local M = {}

---@class WispNvimOptions
M.defaults = {
  --- `wisp` executable.
  wisp_bin = "wisp",
  --- IDE socket path (default: `$XDG_RUNTIME_DIR/wisp-nvim-<pid>.sock`).
  socket_path = nil,
  --- Apply edits and safe commands without asking (passes `--auto-approve`).
  auto_approve = false,
  --- Start the IDE socket on `setup()` (otherwise on the first run).
  auto_start_server = true,
  --- Timeout for LSP queries wisp makes through Neovim.
  lsp_timeout_ms = 3000,
  chat = {
    --- Fold the chat into one summary when a role switches model.
    compact_on_switch = true,
  },
  --- Default models for this Neovim (`models` keys or a unique part); nil = wisp's init.lua.
  roles = { main = nil, assistant = nil },
  assistant = {
    --- "thinker" | "worker" | nil (nil = init.lua).
    works_as = nil,
  },
  ui = {
    --- Where the panel lives: "right" | "left" (sidebar) | "bottom".
    position = "right",
    --- Sidebar width: a fraction of the screen (< 1) or columns.
    width = 0.38,
    --- Bottom panel height: a fraction of the screen (< 1) or rows.
    height = 0.35,
    --- Rows for the prompt under the transcript.
    prompt_height = 3,
    --- Show session/profile/route/server lines in the transcript.
    verbose = false,
    --- Keep the model's thinking (inside the activity fold).
    show_thinking = true,
  },
  context = {
    --- Attach the code window's file (a soft chip) whenever the prompt is focused.
    auto_attach = true,
  },
  review = {
    --- Review edits inline in the real buffer (`ga`/`gr` per hunk). false = per-file prompt.
    inline = true,
  },
  keys = {
    --- Optional global mapping that toggles the panel, e.g. "<leader>aa".
    toggle = nil,
    --- Optional global mapping (normal + visual) for a quick question at the cursor, e.g. "<leader>ak".
    ask = nil,
  },
  --- Optional override: fun(file, hunks, auto_approve): boolean
  on_diff_proposal = nil,
  --- Optional override: fun(kind, summary, detail): boolean
  on_approval = nil,
}

M.options = vim.deepcopy(M.defaults)

local merged_global = false

--- Merge `vim.g.wisp` (once) and then `opts` into the options.
---@param opts? table
---@return table
function M.apply(opts)
  if not merged_global then
    merged_global = true
    local g = vim.g.wisp
    if type(g) == "function" then
      g = g()
    end
    if type(g) == "table" then
      M.options = vim.tbl_deep_extend("force", M.options, g)
    end
  end
  if opts then
    M.options = vim.tbl_deep_extend("force", M.options, opts)
  end
  return M.options
end

return M
