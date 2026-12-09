-- Run progress pushed by wisp (`event` RPC) → statusline component, `User WispEvent`, notifications.
local M = {}

local cfg = require("wisp.config")

M.state = {
  running = false,
  label = nil,
  tools = 0,
  tok_s = nil,
  ok = nil,
  error = nil,
  prompt = nil,
}

local function redraw()
  pcall(vim.cmd, "redrawstatus!")
end

--- Handle one event from wisp core (`ide_event_summary` + run_started/run_finished).
function M.handle(ev)
  if type(ev) ~= "table" then
    return
  end
  local s = M.state
  local t = ev.type
  if t == "run_started" then
    M.state = { running = true, label = "thinking", tools = 0, prompt = ev.prompt }
  elseif t == "tool" then
    s.tools = (s.tools or 0) + 1
    s.label = ev.name
  elseif t == "edit" then
    s.label = "edit " .. vim.fn.fnamemodify(ev.file or "", ":t")
  elseif t == "advisor" then
    s.label = ev.done and "thinking" or string.format("advisor (%s)", ev.trigger or "?")
  elseif t == "inference" then
    s.tok_s = ev.tok_s
  elseif t == "error" then
    s.error = ev.message
  elseif t == "run_finished" then
    s.running = false
    s.ok = ev.ok ~= false
    s.error = ev.error or s.error
    s.label = nil
    if cfg.options.notify and not require("wisp.terminal").is_visible() then
      if s.ok then
        vim.notify(string.format("wisp: done%s", s.tok_s and string.format(" · %.1f tok/s", s.tok_s) or ""))
      else
        vim.notify("wisp: failed: " .. tostring(s.error or "unknown error"), vim.log.levels.ERROR)
      end
    end
  end
  vim.api.nvim_exec_autocmds("User", { pattern = "WispEvent", data = ev, modeline = false })
  redraw()
end

--- Statusline text: `wisp ▸ edit_file` while running, `wisp ✓ 18.2 tok/s` after, "" before.
function M.statusline()
  local s = M.state
  if s.running then
    return "wisp ▸ " .. (s.label or "…")
  end
  if s.ok == nil then
    return ""
  end
  if not s.ok then
    return "wisp ✗"
  end
  return s.tok_s and string.format("wisp ✓ %.1f tok/s", s.tok_s) or "wisp ✓"
end

return M
