--- `:Wisp [sub] [args]` and the same commands as `/sub` in the prompt.
local M = {}

local ROLES = { "main", "assistant" }

local function job()
  return require("wisp.job")
end

--- A command's result, inline in the chat (the panel opens if it is closed).
---@param title string e.g. "/model"
---@param lines string|string[]
---@param group? string
local function say(title, lines, group)
  if type(lines) == "string" then
    lines = { lines }
  end
  require("wisp.panel").open()
  require("wisp.transcript").command(title, lines, group)
end

--- Choose from `items` in the list above the prompt.
local function pick(items, title, on_choice)
  require("wisp.suggest").pick(items, title, on_choice)
end

local function role_label(role)
  local key = job().role_model(role)
  return key or "default (init.lua)"
end

local function set_model(role, key)
  job().set_role_model(role, key)
  say("/model " .. role, role .. " → " .. role_label(role), "WispNotice")
end

--- Pick a model for `role` from the list wisp knows.
local function pick_model(role)
  local current = job().role_model(role)
  local items = { { word = "-", menu = "default from init.lua", current = current == nil } }
  for _, k in ipairs(job().models()) do
    items[#items + 1] = { word = k, menu = k == current and "current" or nil, current = k == current }
  end
  pick(items, role .. " model", function(it)
    set_model(role, it.word ~= "-" and it.word or nil)
  end)
end

---@type { name: string, desc: string, args?: fun(lead: string, words: string[]): string[], run: fun(args: string[]) }[]
local COMMANDS = {
  {
    name = "ask",
    desc = "quick question at the cursor (answer in the panel)",
    run = function()
      require("wisp.ask").open()
    end,
  },
  {
    name = "new",
    desc = "start a new chat",
    run = function()
      job().new_chat()
      require("wisp.transcript").clear()
      require("wisp.panel").set_status("ready", "idle")
    end,
  },
  {
    name = "stop",
    desc = "stop the running turn",
    run = function()
      job().stop()
    end,
  },
  {
    name = "model",
    desc = "model for main / assistant (unloads the old one)",
    args = function(_, words)
      if #words <= 1 then
        return ROLES
      end
      local keys = job().models()
      table.insert(keys, 1, "-")
      return keys
    end,
    run = function(args)
      local role, key = args[1], args[2]
      if not role then
        local items = {}
        for _, r in ipairs(ROLES) do
          items[#items + 1] = { word = r, menu = role_label(r) }
        end
        return pick(items, "model for which role?", function(it)
          pick_model(it.word)
        end)
      end
      if role == "advisor" then
        role = "assistant"
      end
      if not vim.tbl_contains(ROLES, role) then
        -- `:Wisp model 27b` = main
        role, key = "main", role
      end
      if not key then
        return pick_model(role)
      end
      set_model(role, key ~= "-" and key or nil)
    end,
  },
  {
    name = "assistant",
    desc = "assistant works as thinker (advice) or worker (tasks)",
    args = function()
      return { "thinker", "worker", "-" }
    end,
    run = function(args)
      local function set(w)
        job().set_works_as(w ~= "-" and w or nil)
        say("/assistant", "assistant works as " .. (job().works_as() or "init.lua's choice"), "WispNotice")
      end
      local w = args[1]
      if not w then
        local cur = job().works_as()
        return pick({
          { word = "thinker", menu = "gives advice", current = cur == "thinker" },
          { word = "worker", menu = "does tasks", current = cur == "worker" },
          { word = "-", menu = "init.lua's choice", current = cur == nil },
        }, "assistant works as", function(it)
          set(it.word)
        end)
      end
      if w ~= "thinker" and w ~= "worker" and w ~= "-" then
        return say("/assistant " .. w, "use thinker, worker, or -", "WispErr")
      end
      set(w)
    end,
  },
  {
    name = "compact",
    desc = "fold the chat into a summary on the next turn",
    run = function()
      job().request_compact()
      require("wisp.panel").refresh()
      say("/compact", "the next turn starts from a summary of this chat", "WispNotice")
    end,
  },
  {
    name = "config",
    desc = "what wisp uses (machine, roles, models); `edit` opens init.lua",
    args = function()
      return { "show", "edit" }
    end,
    run = function(args)
      if args[1] == "edit" then
        local path = job().init_lua_path()
        local _, win = require("wisp.panel").code_target()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_set_current_win(win)
        end
        vim.cmd.edit(vim.fn.fnameescape(path))
      else
        job().run_output({ "config", "show" }, function(lines, ok)
          say("/config", lines, not ok and "WispErr" or nil)
        end)
      end
    end,
  },
  {
    name = "doctor",
    desc = "check hardware, backend, and models",
    run = function()
      job().run_output({ "doctor" }, function(lines, ok)
        say("/doctor", lines, not ok and "WispErr" or nil)
      end)
    end,
  },
  {
    name = "socket",
    desc = "print the IDE socket path",
    run = function()
      say("/socket", tostring(require("wisp.bridge").ensure_server()))
    end,
  },
}

local by_name = {}
for _, c in ipairs(COMMANDS) do
  by_name[c.name] = c
end

--- All commands (name, desc).
function M.list()
  return COMMANDS
end

--- Run `/name args` typed in the prompt. Returns false when it is not a command.
---@param text string
---@return boolean
function M.run_slash(text)
  local words = vim.split(vim.trim(text:sub(2)), "%s+", { trimempty = true })
  local cmd = by_name[words[1] or ""]
  if not cmd then
    return false
  end
  cmd.run(vim.list_slice(words, 2))
  return true
end

--- `:Wisp` handler.
---@param opts table user-command opts
function M.dispatch(opts)
  local prompt = require("wisp.prompt")
  if opts.range and opts.range > 0 then
    prompt.add_selection(vim.api.nvim_get_current_buf(), opts.line1, opts.line2)
  end
  local words = opts.fargs or {}
  local cmd = by_name[words[1] or ""]
  if cmd then
    return cmd.run(vim.list_slice(words, 2))
  end
  local text = vim.trim(opts.args or "")
  if text == "" then
    if opts.range and opts.range > 0 then
      return require("wisp.panel").open({ focus = "insert" })
    end
    return require("wisp.panel").toggle()
  end
  prompt.refresh_auto_chip()
  prompt.send(text)
end

--- `:Wisp` completion.
function M.complete(lead, cmdline, _)
  local before = cmdline:sub(1, #cmdline - #lead)
  local words = vim.split(vim.trim(before), "%s+", { trimempty = true })
  -- words[1] is "Wisp" (possibly with a range prefix).
  table.remove(words, 1)
  local out = {}
  local candidates
  if #words == 0 then
    candidates = {}
    for _, c in ipairs(COMMANDS) do
      candidates[#candidates + 1] = c.name
    end
  else
    local cmd = by_name[words[1]]
    if not cmd or not cmd.args then
      return {}
    end
    candidates = cmd.args(lead, words)
  end
  for _, c in ipairs(candidates) do
    if vim.startswith(c, lead) then
      out[#out + 1] = c
    end
  end
  return out
end

return M
