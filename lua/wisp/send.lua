-- `:WispSend`: type an `@path:L1-L2` mention into the wisp CLI prompt (the wisp terminal, else
-- your tmux pane, else the clipboard). wisp expands the mention into the snippet itself.
local M = {}

local cfg = require("wisp.config")
local bridge = require("wisp.bridge")

--- Mention text for `buf` and an optional 1-based inclusive line range. Pure.
function M.mention(path, l1, l2)
  local rel = vim.fn.fnamemodify(path, ":.")
  if rel:find("%s") then
    rel = vim.fn.fnamemodify(path, ":p") -- wisp mentions end at whitespace; fall back to full path
  end
  if l1 and l2 then
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    return string.format("@%s:%d-%d ", rel, l1, l2)
  end
  return string.format("@%s ", rel)
end

--- Deliver text to the CLI. Returns where it went: "terminal" | "tmux" | "clipboard".
function M.deliver(text)
  local term = require("wisp.terminal")
  if term.channel() then
    term.send(text, false)
    return "terminal"
  end
  if vim.env.TMUX and vim.fn.executable("tmux") == 1 then
    local target = cfg.options.send.tmux_target or "{last}"
    local res = vim.system({ "tmux", "send-keys", "-t", target, "-l", text }, { text = true }):wait()
    if res.code == 0 then
      return "tmux"
    end
  end
  pcall(vim.fn.setreg, "+", text)
  vim.fn.setreg('"', text)
  return "clipboard"
end

--- `:[range]WispSend`
function M.send(opts)
  local buf = bridge.code_target()
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    vim.notify("wisp: buffer has no file", vim.log.levels.WARN)
    return
  end
  if vim.bo[buf].modified then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("silent! write")
    end)
  end
  local text = (opts and opts.range and opts.range > 0) and M.mention(name, opts.line1, opts.line2)
    or M.mention(name)
  local where = M.deliver(text)
  if where == "clipboard" then
    vim.notify("wisp: copied " .. vim.trim(text) .. " (no wisp terminal or tmux pane)")
  elseif where == "tmux" then
    vim.notify("wisp: sent " .. vim.trim(text) .. " to tmux " .. (cfg.options.send.tmux_target or "{last}"))
  end
end

return M
