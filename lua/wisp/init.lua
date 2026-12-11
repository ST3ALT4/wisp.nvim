--- wisp.nvim: a chat with the `wisp` coding agent in a sidebar panel, with inline review of its
--- edits. See `:help wisp`.
local M = {}

local config = require("wisp.config")

local cleanup_registered = false

local function ensure_cleanup()
  if cleanup_registered then
    return
  end
  cleanup_registered = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("WispNvimCleanup", { clear = true }),
    callback = function()
      require("wisp.job").stop()
      require("wisp.bridge").stop_server()
    end,
  })
end

--- The merged options (read-only use).
M.config = config.options

--- Configure wisp.nvim (optional; `vim.g.wisp` works too).
---@param opts? table see `:help wisp-config`
function M.setup(opts)
  M.config = config.apply(opts)
  ensure_cleanup()
  local key = M.config.keys and M.config.keys.toggle
  if key then
    vim.keymap.set({ "n", "x" }, key, ":Wisp<CR>", { silent = true, desc = "wisp: toggle panel" })
  end
  local ask = M.config.keys and M.config.keys.ask
  if ask then
    vim.keymap.set({ "n", "x" }, ask, ":Wisp ask<CR>", { silent = true, desc = "wisp: ask at the cursor" })
  end
  if M.config.auto_start_server then
    require("wisp.bridge").ensure_server()
  end
end

local function init()
  M.config = config.apply()
  ensure_cleanup()
end

--- Open/close the panel.
function M.toggle()
  init()
  require("wisp.panel").toggle()
end

---@param opts? { focus?: boolean|"insert" }
function M.open(opts)
  init()
  require("wisp.panel").open(opts)
end

function M.close()
  require("wisp.panel").close()
end

--- Quick question in a float at the cursor; the answer streams into the panel.
function M.ask()
  init()
  require("wisp.ask").open()
end

--- Send a prompt as the next turn of the chat.
---@param text string
function M.send(text)
  init()
  require("wisp.prompt").send(text)
end

--- Stop the running turn.
function M.stop()
  require("wisp.job").stop()
end

--- Start a new chat.
function M.new_chat()
  require("wisp.commands").run_slash("/new")
end

--- Choose the model for `main` or `assistant` in this chat (nil = init.lua's choice).
---@param role "main"|"assistant"
---@param key string|nil
function M.set_role_model(role, key)
  init()
  require("wisp.job").set_role_model(role, key)
end

--- `thinker` / `worker` for the assistant in this chat (nil = init.lua's choice).
---@param works_as "thinker"|"worker"|nil
function M.set_works_as(works_as)
  require("wisp.job").set_works_as(works_as)
end

--- Every model wisp knows.
---@return string[]
function M.models()
  init()
  return require("wisp.job").models()
end

--- `wisp config show` as a table, plus wisp's stderr.
function M.config_report()
  init()
  return require("wisp.job").config_report()
end

--- Path of wisp's init.lua.
function M.init_lua_path()
  init()
  return require("wisp.job").init_lua_path()
end

--- Start the IDE socket (if needed) and return its path.
function M.ensure_server()
  init()
  ensure_cleanup()
  return require("wisp.bridge").ensure_server()
end

function M.stop_server()
  require("wisp.bridge").stop_server()
end

--- Current state: socket, run, panel, chat.
function M.status()
  local job = require("wisp.job")
  return {
    socket_path = require("wisp.bridge").socket_path(),
    running = job.running(),
    panel_open = require("wisp.panel").is_open(),
    chat = job.chat_state(),
    main = job.role_model("main"),
    assistant = job.role_model("assistant"),
    works_as = job.works_as(),
    review = require("wisp.review").active(),
  }
end

return M
