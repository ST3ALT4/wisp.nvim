-- Shared, mutable plugin configuration.
local M = {}

---@class WispNvimConfig
M.defaults = {
  --- `wisp` binary (name on $PATH or absolute path).
  wisp_bin = "wisp",
  --- IDE socket path (default: $XDG_RUNTIME_DIR/wisp-nvim-<pid>.sock).
  socket_path = nil,
  --- Apply proposed edits and approve commands without asking.
  auto_approve = false,
  --- Start the IDE bridge (socket + lockfile) in setup().
  auto_start_server = true,
  --- Timeout for LSP queries answered on wisp's behalf.
  lsp_timeout_ms = 3000,
  --- Custom diff handler `fun(file, hunks, auto_approve): boolean` (replaces the diff tab).
  on_diff_proposal = nil,
  --- Custom approval handler `fun(kind, summary, detail): boolean`.
  on_approval = nil,
  --- `vim.notify` when a run finishes or fails while the wisp terminal is hidden.
  notify = true,
  terminal = {
    --- "bottom" | "right" | "float"
    position = "bottom",
    --- Fraction of the editor (0-1) or absolute rows/columns.
    size = 0.3,
  },
  send = {
    --- tmux target for :WispSend when no wisp terminal is open (`tmux send-keys -t`).
    tmux_target = "{last}",
  },
  complete = {
    --- Inline completion is on when `model` (a wisp `models` key) or `url` is set.
    enabled = nil,
    --- wisp `models` key of a FIM model; endpoint comes from `wisp --json server cmd <model>`.
    model = nil,
    --- Explicit llama-server URL (`http://…` or `unix:///path.sock`) instead of `model`.
    url = nil,
    --- Run `wisp server start <model>` once if the server is down.
    auto_start = true,
    debounce_ms = 150,
    n_predict = 128,
    t_max_predict_ms = 500,
    max_prefix_lines = 256,
    max_suffix_lines = 64,
    filetypes_exclude = { "help", "gitcommit", "gitrebase", "TelescopePrompt", "snacks_picker_input", "minifiles" },
    keys = {
      accept = "<Tab>",
      accept_line = "<S-Tab>",
    },
  },
}

M.options = vim.deepcopy(M.defaults)

--- Merge user options (setup() or vim.g.wisp).
function M.set(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return M
