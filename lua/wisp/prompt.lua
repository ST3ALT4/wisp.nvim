--- The prompt under the transcript (`wisp://prompt`): ⏎ sends, history on ↑/↓, `@` completes
--- files and editor context, `/` completes commands. Context chips (e.g. a selection) ride along.
local M = {}

local state = {
  buf = nil,
  history = {},
  hist_idx = nil, -- position while browsing history
  draft = nil, -- text being written before browsing history
  chips = {}, -- { label = "lib.rs:10-20", mention = "@src/lib.rs:10-20" }
  auto_chip = nil, -- soft chip for the code window's file: { label, mention, path }
  files = nil, -- cached file list for @ completion
  files_at = 0,
}

local function valid_buf(b)
  return b ~= nil and vim.api.nvim_buf_is_valid(b)
end

-- Context ---------------------------------------------------------------------------------------

local function rel_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return vim.fn.fnamemodify(name, ":.")
end

--- Attach lines `l1`-`l2` of `buf` to the next prompt.
---@param buf integer
---@param l1 integer
---@param l2 integer
function M.add_selection(buf, l1, l2)
  local path = rel_path(buf)
  if not path then
    return
  end
  local label = string.format("%s:%d-%d", vim.fn.fnamemodify(path, ":t"), l1, l2)
  state.chips[#state.chips + 1] = { label = label, mention = string.format("@%s:%d-%d", path, l1, l2) }
  if state.auto_chip and state.auto_chip.path == path then
    state.auto_chip = nil
  end
  require("wisp.panel").refresh()
end

--- Drop all context chips (the soft file chip comes back the next time the prompt is focused).
function M.clear_chips()
  state.chips = {}
  state.auto_chip = nil
  require("wisp.panel").refresh()
end

--- Point the soft chip at the code window's file and cursor line (`context.auto_attach`).
function M.refresh_auto_chip()
  state.auto_chip = nil
  if not require("wisp.config").options.context.auto_attach then
    return
  end
  local buf, win = require("wisp.panel").code_target()
  local name = vim.api.nvim_buf_get_name(buf)
  if name:match("^wisp://") or vim.bo[buf].buftype ~= "" then
    return
  end
  local path = rel_path(buf)
  if not path then
    return
  end
  for _, c in ipairs(state.chips) do
    if c.mention:find("@" .. path, 1, true) == 1 then
      return -- a selection of this file is already attached
    end
  end
  local line = vim.api.nvim_win_get_cursor(win)[1]
  state.auto_chip = {
    label = string.format("%s:%d", vim.fn.fnamemodify(path, ":t"), line),
    mention = "@" .. path,
    path = path,
  }
  require("wisp.panel").refresh()
end

--- Winbar text for the chips.
function M.chips_label()
  local labels = {}
  if state.auto_chip then
    labels[1] = "⌁ " .. state.auto_chip.label
  end
  for _, c in ipairs(state.chips) do
    labels[#labels + 1] = c.label
  end
  if #labels == 0 then
    return ""
  end
  return "ctx: " .. table.concat(labels, " · ") .. "  "
end

local function diagnostics_text(buf)
  local lines = {}
  for _, d in ipairs(require("wisp.bridge").collect_diagnostics(buf, 30)) do
    lines[#lines + 1] = string.format("%s:%d:%d %s: %s", d.file, d.line, d.col, d.severity, d.message)
  end
  return #lines > 0 and table.concat(lines, "\n") or "(no diagnostics)"
end

--- Turn the special mentions into what wisp understands; returns the prompt for wisp.
---@param text string
---@return string
local function expand(text)
  local code_buf = require("wisp.panel").code_target()
  local path = rel_path(code_buf)
  local extra = {}
  local auto = state.auto_chip
  if auto and not text:find("@buffer", 1, true) and not text:find("@" .. auto.path, 1, true) then
    extra[#extra + 1] = auto.mention
  end
  text = text:gsub("@buffer", function()
    return path and ("@" .. path) or "the current buffer"
  end)
  text = text:gsub("@diagnostics", function()
    extra[#extra + 1] = "Diagnostics:\n" .. diagnostics_text(code_buf)
    return "the diagnostics below"
  end)
  for _, c in ipairs(state.chips) do
    extra[#extra + 1] = c.mention
  end
  if #extra > 0 then
    text = text .. "\n\n" .. table.concat(extra, "\n")
  end
  return text
end

-- Completion ------------------------------------------------------------------------------------

local function project_files()
  local now = vim.uv.now()
  if state.files and now - state.files_at < 30000 then
    return state.files
  end
  local files = {}
  local ok, res = pcall(function()
    return vim.system({ "git", "ls-files", "--cached", "--others", "--exclude-standard" }, { text = true }):wait(1500)
  end)
  if ok and res.code == 0 then
    for line in (res.stdout or ""):gmatch("[^\n]+") do
      files[#files + 1] = line
      if #files >= 5000 then
        break
      end
    end
  end
  state.files, state.files_at = files, now
  return files
end

local SPECIAL = {
  { word = "@buffer", menu = "the file in the code window" },
  { word = "@diagnostics", menu = "its diagnostics" },
}

--- Items for `@<typed>`.
function M.mention_items(typed)
  local items = {}
  local low = typed:lower()
  for _, s in ipairs(SPECIAL) do
    if s.word:sub(2):find(low, 1, true) == 1 then
      items[#items + 1] = { word = s.word, menu = s.menu }
    end
  end
  for _, f in ipairs(project_files()) do
    if low == "" or f:lower():find(low, 1, true) then
      items[#items + 1] = { word = "@" .. f, menu = "file" }
      if #items >= 200 then
        break
      end
    end
  end
  return items
end

--- Items for `/<typed>`.
function M.command_items(typed)
  local items = {}
  for _, c in ipairs(require("wisp.commands").list()) do
    if c.name:find(typed, 1, true) == 1 then
      items[#items + 1] = { word = "/" .. c.name, menu = c.desc }
    end
  end
  return items
end

--- `@` / `/` suggestions for a prompt-like buffer (the panel prompt or the ask float), shown in
--- their own float above the input so they never cover what is being typed (`wisp.suggest`).
---@param buf integer
function M.complete_now(buf)
  local suggest = require("wisp.suggest")
  if vim.api.nvim_get_current_buf() ~= buf then
    suggest.hide()
    return
  end
  local win = vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(win)
  local line = vim.api.nvim_get_current_line():sub(1, cursor[2])
  local at_start, typed = line:match("()@([^%s@]*)$")
  if at_start and (at_start == 1 or line:sub(at_start - 1, at_start - 1):match("[%s%(%[]")) then
    suggest.show(win, at_start, M.mention_items(typed), " @ context ")
    return
  end
  local cmd = line:match("^/(%w*)$")
  if cmd and cursor[1] == 1 then
    suggest.show(win, 1, M.command_items(cmd), " / commands ")
    return
  end
  suggest.hide()
end

-- History and sending ---------------------------------------------------------------------------

local function set_text(text)
  local lines = vim.split(text or "", "\n", { plain = true })
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  local last = #lines
  pcall(vim.api.nvim_win_set_cursor, 0, { last, #lines[last] })
end

local function get_text()
  return table.concat(vim.api.nvim_buf_get_lines(state.buf, 0, -1, false), "\n")
end

local function browse(delta)
  local h = state.history
  if #h == 0 then
    return false
  end
  if not state.hist_idx then
    if delta > 0 then
      return false
    end
    state.draft = get_text()
    state.hist_idx = #h + 1
  end
  local idx = state.hist_idx + delta
  if idx < 1 then
    return true
  end
  if idx > #h then
    state.hist_idx = nil
    set_text(state.draft or "")
    return true
  end
  state.hist_idx = idx
  set_text(h[idx])
  return true
end

--- Send what is in the prompt (or run it as a `/command`).
function M.submit()
  local text = vim.trim(get_text())
  if text == "" then
    return
  end
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, { "" })
  state.hist_idx, state.draft = nil, nil
  if state.history[#state.history] ~= text then
    state.history[#state.history + 1] = text
  end
  if text:sub(1, 1) == "/" and require("wisp.commands").run_slash(text) then
    return
  end
  M.send(text)
end

--- Send `text` with the current chips; clears them.
---@param text string
function M.send(text)
  local label = M.chips_label():gsub("^ctx: ", ""):gsub("%s+$", "")
  local prompt = expand(text)
  state.chips = {}
  state.auto_chip = nil
  require("wisp.job").send(prompt, text, label)
  require("wisp.panel").refresh()
end

-- Buffer ----------------------------------------------------------------------------------------

function M.buf()
  if valid_buf(state.buf) then
    return state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "wisp_prompt"
  pcall(vim.api.nvim_buf_set_name, buf, "wisp://prompt")
  state.buf = buf

  local function map(modes, lhs, fn, desc)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, silent = true, nowait = true, desc = "wisp: " .. desc })
  end
  local suggest = require("wisp.suggest")
  map({ "n", "i" }, "<CR>", function()
    if suggest.visible() then
      suggest.accept()
      return
    end
    vim.cmd("stopinsert")
    M.submit()
  end, "send")
  map("i", "<C-j>", function()
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "n", false)
  end, "new line")
  map("i", "<S-CR>", function()
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "n", false)
  end, "new line")
  map({ "n", "i" }, "<Up>", function()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    if suggest.visible() then
      suggest.move(-1)
    elseif row > 1 or not browse(-1) then
      vim.api.nvim_feedkeys(vim.keycode("<Up>"), "n", false)
    end
  end, "previous prompt")
  map({ "n", "i" }, "<Down>", function()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local last = vim.api.nvim_buf_line_count(buf)
    if suggest.visible() then
      suggest.move(1)
    elseif row < last or not browse(1) then
      vim.api.nvim_feedkeys(vim.keycode("<Down>"), "n", false)
    end
  end, "next prompt")
  map({ "n", "i" }, "<C-c>", function()
    require("wisp.job").stop()
  end, "stop")
  map({ "n", "i" }, "<M-x>", M.clear_chips, "drop attached context")
  map("n", "q", function()
    require("wisp.panel").close()
  end, "hide panel")

  suggest.attach(buf, M.complete_now)
  return buf
end

return M
