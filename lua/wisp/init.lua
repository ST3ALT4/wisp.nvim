-- wisp.nvim: Neovim as the IDE half of the `wisp` CLI.
--
-- You run `wisp` in a terminal (a tmux pane, or `:Wisp`). Neovim answers it: editor context and
-- LSP, proposed edits as native diff tabs, buffer reloads, progress in your statusline. Plus
-- `:WispSend` (range → `@file:L-R` in the CLI prompt), `:WispSessions`, and FIM ghost text.
local M = {}

local cfg = require("wisp.config")

M.config = cfg.options

local function load_global()
  local g = vim.g.wisp
  if type(g) == "function" then
    g = g()
  end
  return type(g) == "table" and g or {}
end

--- Configure the plugin (optional; `vim.g.wisp = {...}` works too).
function M.setup(opts)
  cfg.set(vim.tbl_deep_extend("force", load_global(), opts or {}))
  M.config = cfg.options
  vim.api.nvim_set_hl(0, "WispDiffTitle", { link = "Title", default = true })
  if cfg.options.auto_start_server then
    require("wisp.bridge").start()
  end
  require("wisp.complete").setup()
  M._did_setup = true
end

local function ensure_setup()
  if not M._did_setup then
    M.setup({})
  end
end

--- Socket `wisp run` connects to (starts the bridge if needed).
function M.socket()
  ensure_setup()
  return require("wisp.bridge").start()
end

--- `:Wisp [args]`: toggle the wisp terminal, or run `wisp <args>` in it.
function M.wisp(args)
  M.socket()
  require("wisp.terminal").run(args)
end

--- `:[range]WispSend`
function M.send(opts)
  ensure_setup()
  require("wisp.send").send(opts)
end

--- `:WispSessions`
function M.sessions()
  ensure_setup()
  require("wisp.sessions").pick()
end

--- `:WispComplete [toggle|enable|disable|status]`
function M.complete(arg)
  ensure_setup()
  require("wisp.complete").command(arg)
end

--- Statusline component (`""` until the first run).
function M.statusline()
  return require("wisp.status").statusline()
end

--- Stop the bridge (socket + lockfile).
function M.stop_server()
  require("wisp.bridge").stop()
end

return M
