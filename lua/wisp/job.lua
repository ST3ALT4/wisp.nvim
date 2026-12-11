--- Running wisp and the chat it continues: session id, per-chat model choices, compaction.
local M = {}

local config = require("wisp.config")

--- The current chat.
local chat = {
  session_id = nil, -- the last session; the next run continues it
  roles = {}, -- role -> model key chosen in this chat (overrides config.roles)
  works_as = nil, -- "thinker" | "worker" chosen in this chat
  pending_compact = false, -- fold the chat into a summary on the next run
  loaded = {}, -- role -> model key wisp reported for the last run
  tok_s = nil,
}

local active = nil -- the running vim.system job
local config_error_notified = false

-- Chat state ------------------------------------------------------------------------------------

--- The model a role will use next: this chat's choice, then `setup({ roles })`, then nil
--- (= wisp's init.lua).
---@param role "main"|"assistant"
---@return string|nil
function M.role_model(role)
  return chat.roles[role] or config.options.roles[role]
end

--- `thinker` / `worker` for the next run (nil = init.lua).
function M.works_as()
  return chat.works_as or config.options.assistant.works_as
end

--- Choose the model of `role` for this chat (nil = back to the default). Switching in an
--- ongoing chat folds it into a summary first (`chat.compact_on_switch`).
---@param role "main"|"assistant"
---@param key string|nil
function M.set_role_model(role, key)
  if key == "" or key == "-" then
    key = nil
  end
  local changed = chat.roles[role] ~= key
  chat.roles[role] = key
  if changed and chat.session_id and config.options.chat.compact_on_switch then
    chat.pending_compact = true
  end
  require("wisp.panel").refresh()
end

---@param works_as "thinker"|"worker"|nil
function M.set_works_as(works_as)
  if works_as == "" or works_as == "-" then
    works_as = nil
  end
  chat.works_as = works_as
  require("wisp.panel").refresh()
end

--- Fold the chat into one summary on the next run.
function M.request_compact()
  if chat.session_id then
    chat.pending_compact = true
  end
end

--- Start a new chat (the transcript is cleared by the caller).
function M.new_chat()
  M.stop()
  chat.session_id = nil
  chat.pending_compact = false
  require("wisp.panel").refresh()
end

--- A copy of the chat state (for `status()` and tests).
function M.chat_state()
  return vim.deepcopy(chat)
end

local function short(key)
  local s = tostring(key or ""):gsub("%-q%d.*$", "")
  s = s:gsub("%.gguf$", "")
  return s
end

--- Right side of the panel winbar: who does what, and the last speed.
--- `opts.short`: the main model, `+asst` when an assistant is set, and the speed (narrow sidebars).
---@param opts? { short?: boolean }
function M.winbar_info(opts)
  local parts = {}
  local main = M.role_model("main") or chat.loaded.main
  if opts and opts.short then
    if main then
      parts[#parts + 1] = short(main)
    end
    if M.role_model("assistant") or chat.loaded.assistant then
      parts[#parts + 1] = "+asst"
    end
    if chat.tok_s then
      parts[#parts + 1] = string.format("%.0ft/s", chat.tok_s)
    end
    return table.concat(parts, " ")
  end
  if main then
    parts[#parts + 1] = "main " .. short(main)
  end
  local asst = M.role_model("assistant") or chat.loaded.assistant
  if asst then
    local w = M.works_as()
    parts[#parts + 1] = "assistant " .. short(asst) .. (w and (" (" .. w .. ")") or "")
  end
  if chat.pending_compact then
    parts[#parts + 1] = "compact next"
  end
  if chat.tok_s then
    parts[#parts + 1] = string.format("%.1f tok/s", chat.tok_s)
  end
  return table.concat(parts, " · ")
end

-- wisp queries ----------------------------------------------------------------------------------

--- Run `wisp --json <args>` and decode stdout.
---@param args string[]
---@return table|nil decoded, string stderr
function M.wisp_json(args)
  local bin = config.options.wisp_bin
  if vim.fn.executable(bin) == 0 then
    return nil, "wisp binary not found: " .. tostring(bin)
  end
  local cmd = { bin, "--json" }
  vim.list_extend(cmd, args)
  local ok, res = pcall(function()
    return vim.system(cmd, { text = true }):wait(5000)
  end)
  if not ok then
    return nil, tostring(res)
  end
  local dec_ok, decoded = pcall(vim.json.decode, res.stdout or "", { luanil = { object = true, array = true } })
  if res.code ~= 0 or not dec_ok or type(decoded) ~= "table" then
    local err = vim.trim(res.stderr or "")
    return nil, err ~= "" and err or ("exit " .. tostring(res.code))
  end
  return decoded, res.stderr or ""
end

--- `wisp config show` as a table, plus wisp's stderr (holds a config error, if any).
function M.config_report()
  return M.wisp_json({ "config", "show" })
end

--- Every model wisp knows (folders, `models`, remote refs), sorted.
---@return string[]
function M.models()
  local report = M.config_report()
  local keys = {}
  for _, m in ipairs(report and report.model_details or {}) do
    keys[#keys + 1] = m.key
  end
  if #keys == 0 and report then
    keys = vim.deepcopy(report.models or {})
  end
  table.sort(keys)
  return keys
end

--- Path of the init.lua wisp loads.
function M.init_lua_path()
  local report = M.config_report()
  if report and type(report.init_lua) == "string" and report.init_lua ~= "" then
    return report.init_lua
  end
  local base = vim.env.XDG_CONFIG_HOME or vim.fs.joinpath(vim.env.HOME or "~", ".config")
  return vim.fs.joinpath(base, "wisp", "init.lua")
end

-- Running ---------------------------------------------------------------------------------------

--- Arguments for one chat turn.
---@param prompt string
---@param socket string|nil
---@return string[]
function M.run_args(prompt, socket)
  local args = { config.options.wisp_bin, "--json", "run", "--no-stdin" }
  if socket then
    vim.list_extend(args, { "--ide-socket", socket })
  end
  if config.options.auto_approve then
    args[#args + 1] = "--auto-approve"
  end
  if chat.session_id then
    vim.list_extend(args, { "--continue", chat.session_id })
    if chat.pending_compact then
      args[#args + 1] = "--compact"
    end
  end
  for _, role in ipairs({ "main", "assistant" }) do
    local key = M.role_model(role)
    if key then
      vim.list_extend(args, { "--role", role .. "=" .. key })
    end
  end
  local w = M.works_as()
  if w then
    vim.list_extend(args, { "--assistant", w })
  end
  vim.list_extend(args, { "--", prompt })
  return args
end

local function line_pump(on_line)
  local pending = ""
  return function(err, data)
    if err then
      return
    end
    if not data then
      if pending ~= "" then
        local tail = pending
        pending = ""
        vim.schedule(function()
          on_line(tail)
        end)
      end
      return
    end
    pending = pending .. data
    local ready = {}
    while true do
      local nl = pending:find("\n", 1, true)
      if not nl then
        break
      end
      ready[#ready + 1] = (pending:sub(1, nl - 1):gsub("\r$", ""))
      pending = pending:sub(nl + 1)
    end
    if #ready > 0 then
      vim.schedule(function()
        for _, l in ipairs(ready) do
          on_line(l)
        end
      end)
    end
  end
end

local function on_event(ev)
  local kind = ev.type or ev.kind
  if kind == "session_started" then
    chat.session_id = ev.session_id or chat.session_id
    chat.pending_compact = false
    chat.loaded.main = ev.model
  elseif kind == "model_switched" then
    chat.loaded[ev.role] = ev.to
  elseif kind == "inference_completed" and type(ev.stats) == "table" then
    local st = ev.stats
    if st.decode_tokens and st.decode_ms and st.decode_ms > 0 then
      chat.tok_s = st.decode_tokens * 1000 / st.decode_ms
    end
  end
  require("wisp.transcript").on_event(ev)
  if kind == "session_started" or kind == "model_switched" or kind == "inference_completed" then
    require("wisp.panel").refresh()
  end
end

local function on_stdout(line)
  if line == "" then
    return
  end
  local ok, ev = pcall(vim.json.decode, line)
  if ok and type(ev) == "table" and (ev.type or ev.kind) then
    on_event(ev)
  else
    require("wisp.transcript").raw(line)
  end
end

--- wisp prints this on stderr and falls back to defaults when init.lua is broken.
local CONFIG_ERROR_MARK = "Lua config not applied"

local function on_stderr(line)
  if line == "" then
    return
  end
  local transcript = require("wisp.transcript")
  if line:find(CONFIG_ERROR_MARK, 1, true) then
    local detail = vim.trim(line:match("using defaults:%s*(.*)$") or line)
    transcript.note("  ✗ config: " .. detail, "WispErr")
    transcript.note("    wisp is running on its defaults · :Wisp config edit", "WispMuted")
    if not config_error_notified then
      config_error_notified = true
      vim.notify("wisp: init.lua not applied, running on defaults.\n" .. detail, vim.log.levels.ERROR)
    end
  elseif line:match("^Error:") or line:match("^error:") then
    transcript.note("  ✗ " .. line:gsub("^[Ee]rror:%s*", ""), "WispErr")
  else
    transcript.raw(line)
  end
end

--- Is a run in progress?
function M.running()
  return active ~= nil
end

--- Send one prompt as the next turn of the chat.
---@param prompt string the text wisp gets (mentions included)
---@param shown string the text shown in the transcript
---@param ctx_label string|nil
function M.send(prompt, shown, ctx_label)
  local panel = require("wisp.panel")
  local transcript = require("wisp.transcript")
  if active then
    vim.notify("wisp: still running (:Wisp stop to cancel)", vim.log.levels.WARN)
    return
  end
  if vim.fn.executable(config.options.wisp_bin) == 0 then
    vim.notify("wisp: binary not found: " .. tostring(config.options.wisp_bin), vim.log.levels.ERROR)
    return
  end
  local socket = require("wisp.bridge").ensure_server()
  panel.open()
  transcript.begin_turn(shown, ctx_label)
  -- A switch makes wisp unload one model and load another before anything streams.
  panel.set_status(chat.pending_compact and "switching model · compacting…" or "starting…", "running")

  local job
  job = vim.system(M.run_args(prompt, socket), {
    text = true,
    stdout = line_pump(on_stdout),
    stderr = line_pump(on_stderr),
  }, function(res)
    vim.schedule(function()
      if active == job then
        active = nil
      end
      local ok = res.code == 0
      if res.code == 143 or res.code == 130 or res.signal == 15 then
        transcript.note("  ■ stopped", "WispMuted")
        transcript.finish(false)
        panel.set_status("stopped", "idle")
      else
        transcript.finish(ok)
        panel.set_status(ok and "done" or string.format("exited (%d)", res.code), ok and "ok" or "error")
      end
    end)
  end)
  active = job
end

--- Stop the running turn.
function M.stop()
  if active then
    local job = active
    active = nil
    pcall(function()
      job:kill("sigterm")
    end)
  end
end

--- Run a wisp command and show its output in a float (`config show`, `doctor`).
---@param args string[]
---@param title string
function M.show_output(args, title)
  local cmd = { config.options.wisp_bin, "--color", "never" }
  vim.list_extend(cmd, args)
  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      local text = (res.stdout or "") .. ((res.stderr or "") ~= "" and ("\n" .. res.stderr) or "")
      local lines = vim.split(vim.trim(text), "\n", { plain = true })
      local buf = vim.api.nvim_create_buf(false, true)
      vim.bo[buf].bufhidden = "wipe"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modifiable = false
      local width = math.min(vim.o.columns - 4, 110)
      local height = math.min(#lines, vim.o.lines - 6)
      local win = vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = math.max(1, height),
        row = math.floor((vim.o.lines - height) / 2) - 1,
        col = math.floor((vim.o.columns - width) / 2),
        style = "minimal",
        border = "rounded",
        title = " " .. title .. " ",
        footer = " q close ",
        footer_pos = "right",
      })
      for _, k in ipairs({ "q", "<Esc>" }) do
        vim.keymap.set("n", k, function()
          pcall(vim.api.nvim_win_close, win, true)
        end, { buffer = buf, nowait = true })
      end
    end)
  end)
end

return M
