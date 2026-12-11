--- `:Wisp [sub] [args]` and the same commands as `/sub` in the prompt.
local M = {}

local ROLES = { "main", "assistant" }

local function job()
  return require("wisp.job")
end

local function notify(msg)
  vim.notify("wisp: " .. msg, vim.log.levels.INFO)
end

local function role_label(role)
  local key = job().role_model(role)
  return key or "default (init.lua)"
end

--- Pick a model for `role` from the list wisp knows.
local function pick_model(role)
  local keys = job().models()
  local current = job().role_model(role)
  local items = { "- (default from init.lua)" }
  for _, k in ipairs(keys) do
    items[#items + 1] = (k == current) and (k .. "  ✓") or k
  end
  vim.ui.select(items, { prompt = "wisp " .. role .. " model" }, function(choice, idx)
    if not choice then
      return
    end
    job().set_role_model(role, idx > 1 and keys[idx - 1] or nil)
    notify(role .. " → " .. role_label(role))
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
        vim.ui.select(ROLES, {
          prompt = "wisp: switch which role?",
          format_item = function(r)
            return string.format("%-9s %s", r, role_label(r))
          end,
        }, function(r)
          if r then
            pick_model(r)
          end
        end)
        return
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
      job().set_role_model(role, key)
      notify(role .. " → " .. role_label(role))
    end,
  },
  {
    name = "assistant",
    desc = "assistant works as thinker (advice) or worker (tasks)",
    args = function()
      return { "thinker", "worker", "-" }
    end,
    run = function(args)
      local w = args[1]
      if w and w ~= "thinker" and w ~= "worker" and w ~= "-" then
        return vim.notify("wisp: use thinker, worker, or -", vim.log.levels.WARN)
      end
      job().set_works_as(w)
      notify("assistant works as " .. (job().works_as() or "init.lua's choice"))
    end,
  },
  {
    name = "compact",
    desc = "fold the chat into a summary on the next turn",
    run = function()
      job().request_compact()
      require("wisp.panel").refresh()
      notify("the next turn starts from a summary of this chat")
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
        job().show_output({ "config", "show" }, "wisp config")
      end
    end,
  },
  {
    name = "doctor",
    desc = "check hardware, backend, and models",
    run = function()
      job().show_output({ "doctor" }, "wisp doctor")
    end,
  },
  {
    name = "socket",
    desc = "print the IDE socket path",
    run = function()
      notify("socket " .. tostring(require("wisp.bridge").ensure_server()))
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
