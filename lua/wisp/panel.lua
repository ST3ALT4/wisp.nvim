--- The wisp panel: a sidebar (right/left) or a bottom split. Transcript on top, prompt below,
--- status in the winbar.
local M = {}

local uv = vim.uv
local config = require("wisp.config")

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local state = {
  chat_win = nil,
  prompt_win = nil,
  code_win = nil,
  size = nil, -- width (sidebar) or height (bottom), remembered after the user resizes
  size_pos = nil, -- the position `size` was measured for
  status = "ready",
  status_state = "idle", -- idle | running | ok | error
  started = nil,
  spinner = 1,
  timer = nil,
}

local function valid_win(w)
  return w ~= nil and vim.api.nvim_win_is_valid(w)
end

local function is_wisp_buf(buf)
  return vim.api.nvim_buf_get_name(buf):match("^wisp://") ~= nil
end

local function define_highlights()
  local links = {
    WispTitle = "Title",
    WispUser = "Title",
    WispMuted = "Comment",
    WispActivity = "Comment",
    WispRunning = "DiagnosticWarn",
    WispOk = "DiagnosticOk",
    WispErr = "DiagnosticError",
    WispNotice = "DiagnosticInfo",
    WispDiffAdd = "DiffAdd",
    WispDiffDel = "DiffDelete",
    WispDiffHunk = "DiffChange",
    WispReviewHint = "DiagnosticVirtualTextInfo",
    WispChip = "Special",
  }
  for name, target in pairs(links) do
    vim.api.nvim_set_hl(0, name, { default = true, link = target })
  end
end
define_highlights()

local group = vim.api.nvim_create_augroup("WispPanel", { clear = true })
vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = define_highlights })
local function position()
  local p = config.options.ui.position
  if p == "left" or p == "bottom" then
    return p
  end
  return "right"
end

local function is_side()
  return position() ~= "bottom"
end

-- Remember the last ordinary code window: that is what wisp sees and edits.
vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter" }, {
  group = group,
  callback = function()
    local win = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_get_current_buf()
    if vim.api.nvim_win_get_config(win).relative == "" and not is_wisp_buf(buf) then
      state.code_win = win
    end
  end,
})
-- Entering the prompt: refresh the soft "current file" chip.
vim.api.nvim_create_autocmd("WinEnter", {
  group = group,
  callback = function()
    if valid_win(state.prompt_win) and vim.api.nvim_get_current_win() == state.prompt_win then
      require("wisp.prompt").refresh_auto_chip()
    end
  end,
})
vim.api.nvim_create_autocmd("WinResized", {
  group = group,
  callback = function()
    if valid_win(state.chat_win) and valid_win(state.prompt_win) then
      if is_side() then
        state.size = vim.api.nvim_win_get_width(state.chat_win)
      else
        state.size = vim.api.nvim_win_get_height(state.chat_win) + vim.api.nvim_win_get_height(state.prompt_win) + 1
      end
      state.size_pos = position()
      M.refresh()
    end
  end,
})

--- The code window and buffer wisp works with (never the panel).
---@return integer buf, integer win
function M.code_target()
  local win = state.code_win
  if not valid_win(win) then
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local b = vim.api.nvim_win_get_buf(w)
      if vim.api.nvim_win_get_config(w).relative == "" and not is_wisp_buf(b) then
        win = w
        break
      end
    end
  end
  if not valid_win(win) then
    win = vim.api.nvim_get_current_win()
  end
  return vim.api.nvim_win_get_buf(win), win
end

--- Show `buf` in the code window and move there (used by inline review).
---@param buf integer
function M.show_in_code_window(buf)
  local _, win = M.code_target()
  if not valid_win(win) or win == state.chat_win or win == state.prompt_win then
    local pos = position()
    vim.cmd(pos == "right" and "topleft vsplit" or pos == "left" and "botright vsplit" or "topleft split")
    win = vim.api.nvim_get_current_win()
    if pos ~= "bottom" and valid_win(state.chat_win) then
      pcall(vim.api.nvim_win_set_width, state.chat_win, M.panel_size())
    end
  end
  vim.api.nvim_win_set_buf(win, buf)
  vim.api.nvim_set_current_win(win)
  state.code_win = win
end

function M.chat_win()
  return valid_win(state.chat_win) and state.chat_win or nil
end

function M.prompt_win()
  return valid_win(state.prompt_win) and state.prompt_win or nil
end

function M.is_open()
  return valid_win(state.chat_win)
end

--- Width (sidebar) or height (bottom) the panel opens with.
---@return integer
function M.panel_size()
  local pos = position()
  if state.size and state.size_pos == pos then
    return state.size
  end
  if pos == "bottom" then
    local h = config.options.ui.height or 0.35
    if h < 1 then
      h = math.floor(vim.o.lines * h)
    end
    return math.max(8, math.min(h, vim.o.lines - 6))
  end
  local w = config.options.ui.width or 0.38
  if w < 1 then
    w = math.floor(vim.o.columns * w)
  end
  return math.max(math.min(44, vim.o.columns - 20), math.min(w, vim.o.columns - 40))
end

local function style_win(win, fixheight)
  local wo = vim.wo[win]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.statuscolumn = ""
  wo.spell = false
  wo.wrap = true
  wo.linebreak = true
  wo.winfixheight = fixheight
  wo.winfixwidth = is_side()
  wo.cursorline = false
end

local function escape(s)
  return (tostring(s or ""):gsub("%%", "%%%%"))
end

--- Redraw both winbars (status, models, context chips).
function M.refresh()
  if valid_win(state.chat_win) then
    local icon, hl = "●", "WispMuted"
    if state.status_state == "running" then
      icon, hl = SPINNER[state.spinner], "WispRunning"
    elseif state.status_state == "ok" then
      icon, hl = "✓", "WispOk"
    elseif state.status_state == "error" then
      icon, hl = "✗", "WispErr"
    end
    local elapsed = ""
    if state.started then
      elapsed = string.format(" %.0fs", (uv.hrtime() - state.started) / 1e9)
    end
    local job = require("wisp.job")
    local width = vim.api.nvim_win_get_width(state.chat_win)
    local left = string.format(" wisp %s %s%s", icon, state.status, elapsed)
    local info = job.winbar_info()
    if vim.fn.strdisplaywidth(left .. "  " .. info .. " ") > width then
      info = job.winbar_info({ short = true })
      if vim.fn.strdisplaywidth(left .. "  " .. info .. " ") > width then
        info = ""
      end
    end
    vim.wo[state.chat_win].winbar = string.format(
      "%%#WispTitle# wisp %%#%s#%s %s%s%%#WispMuted#%%=%s ",
      hl,
      icon,
      escape(state.status),
      escape(elapsed),
      escape(info)
    )
  end
  if valid_win(state.prompt_win) then
    local width = vim.api.nvim_win_get_width(state.prompt_win)
    local hints = width >= 90 and "⏎ send · ^J newline · @ files · / commands · q hide" or "⏎ send · @ · / · q"
    local room = width - vim.fn.strdisplaywidth(hints) - 6
    local chips = require("wisp.prompt").chips_label()
    if room < 1 then
      chips = ""
    elseif vim.fn.strdisplaywidth(chips) > room then
      chips = vim.fn.strcharpart(chips, 0, math.max(0, room - 1)) .. "…"
    end
    vim.wo[state.prompt_win].winbar = string.format(
      "%%#WispTitle# ❯ %%#WispChip#%s%%#WispMuted#%%=%s ",
      escape(chips),
      escape(hints)
    )
  end
end

local function stop_timer()
  if state.timer then
    pcall(function()
      state.timer:stop()
      state.timer:close()
    end)
    state.timer = nil
  end
end

--- Set the status shown in the winbar.
---@param text string
---@param st? "idle"|"running"|"ok"|"error"
function M.set_status(text, st)
  state.status = text
  st = st or "idle"
  if st == "running" and state.status_state ~= "running" then
    state.started = uv.hrtime()
  elseif st ~= "running" then
    state.started = nil
  end
  state.status_state = st
  if st == "running" and not state.timer then
    state.timer = uv.new_timer()
    state.timer:start(
      120,
      120,
      vim.schedule_wrap(function()
        state.spinner = state.spinner % #SPINNER + 1
        M.refresh()
      end)
    )
  elseif st ~= "running" then
    stop_timer()
  end
  M.refresh()
end

--- Open the panel. `opts.focus`: put the cursor in the prompt (and insert mode when "insert").
---@param opts? { focus?: boolean|"insert" }
function M.open(opts)
  opts = opts or {}
  local from = vim.api.nvim_get_current_win()
  if not valid_win(state.chat_win) then
    local transcript = require("wisp.transcript")
    local pos = position()
    local split = ({ right = "botright vertical", left = "topleft vertical", bottom = "botright" })[pos]
    vim.cmd(string.format("%s %dsplit", split, M.panel_size()))
    state.chat_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(state.chat_win, transcript.buf())
    style_win(state.chat_win, pos == "bottom")
    transcript.setup_window(state.chat_win)

    vim.cmd(string.format("belowright %dsplit", math.max(1, config.options.ui.prompt_height or 3)))
    state.prompt_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(state.prompt_win, require("wisp.prompt").buf())
    style_win(state.prompt_win, true)
    transcript.scroll_to_end()
  end
  if opts.focus then
    require("wisp.prompt").refresh_auto_chip()
  end
  M.refresh()
  if opts.focus then
    vim.api.nvim_set_current_win(state.prompt_win)
    if opts.focus == "insert" then
      vim.cmd("startinsert!")
    end
  elseif valid_win(from) and from ~= state.chat_win and from ~= state.prompt_win then
    vim.api.nvim_set_current_win(from)
  end
end

function M.close()
  for _, w in ipairs({ state.prompt_win, state.chat_win }) do
    if valid_win(w) then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
  state.chat_win, state.prompt_win = nil, nil
  if valid_win(state.code_win) then
    vim.api.nvim_set_current_win(state.code_win)
  end
end

function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open({ focus = "insert" })
  end
end

return M
