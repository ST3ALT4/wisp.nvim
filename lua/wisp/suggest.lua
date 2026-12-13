--- `@` / `/` suggestions in their own small float, docked right above (or below) the input
--- window, so they never cover the text being typed. Replaces the built-in popup menu.
local M = {}

local ns = vim.api.nvim_create_namespace("wisp_suggest")
local MAX_ROWS = 8

local state = {
  buf = nil,
  win = nil,
  target_win = nil,
  items = {},
  sel = 1,
  start = nil, -- 1-based byte column where the replaced text starts
  row = nil, -- 1-based line in the target buffer
  -- Pick mode (a command's options): { all, on_choice, title, buf, draft }. Typing filters.
  pick = nil,
}

local function valid_win(w)
  return w ~= nil and vim.api.nvim_win_is_valid(w)
end

local function ensure_buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  state.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.buf].bufhidden = "hide"
  return state.buf
end

--- Is the suggestion list showing?
function M.visible()
  return valid_win(state.win) and (#state.items > 0 or state.pick ~= nil)
end

--- Close the list. Leaving a pick puts back whatever was in the prompt before it.
function M.hide()
  if valid_win(state.win) then
    pcall(vim.api.nvim_win_close, state.win, true)
  end
  state.win, state.items, state.sel = nil, {}, 1
  local p = state.pick
  state.pick = nil
  if p and vim.api.nvim_buf_is_valid(p.buf) then
    vim.api.nvim_buf_set_lines(p.buf, 0, -1, false, p.draft)
  end
end

-- Where the float goes: right above the target window, or below it when there is no room
-- (e.g. the ask float near the top of the screen). Floats with a border are accounted for.
local function placement(target, height)
  local pos = vim.api.nvim_win_get_position(target) -- outer top-left (0-based): winbar/border included
  local cfg = vim.api.nvim_win_get_config(target)
  local bordered = cfg.relative ~= "" and cfg.border ~= nil and cfg.border ~= "none" and cfg.border ~= ""
  local b = bordered and 1 or 0
  local top = pos[1]
  local bottom = pos[1] + vim.api.nvim_win_get_height(target) + 2 * b
  local col = pos[2]
  local width = vim.api.nvim_win_get_width(target) + 2 * b - 2
  local total = height + 2
  local room = vim.o.lines - vim.o.cmdheight - bottom - 2
  -- The panel prompt: above (over the transcript's last lines). The ask float sits under the code
  -- cursor, so there below, to keep the line being asked about in view.
  local above = top >= total or top >= room
  if bordered then
    above = room < height and top > room
  end
  if above then
    return { anchor = "SW", row = top, col = col, width = math.max(10, width), height = math.min(height, top - 2) }
  end
  return { anchor = "NW", row = bottom, col = col, width = math.max(10, width), height = math.min(height, room) }
end

local function render(title)
  local buf = ensure_buf()
  local lines, marks = {}, {}
  for i, it in ipairs(state.items) do
    local menu = it.menu or ""
    lines[i] = " " .. it.word .. (menu ~= "" and ("  " .. menu) or "")
    if menu ~= "" then
      marks[#marks + 1] = { i - 1, #it.word + 3 }
    end
  end
  if #lines == 0 then
    lines[1] = " no match"
    marks[1] = { 0, 1 }
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = #lines[m[1] + 1], hl_group = "WispMuted" })
  end

  local p = placement(state.target_win, math.min(#lines, MAX_ROWS))
  if p.height < 1 then
    M.hide()
    return
  end
  local opts = {
    relative = "editor",
    anchor = p.anchor,
    row = p.row,
    col = p.col,
    width = p.width,
    height = p.height,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "left",
    footer = M.footer(),
    footer_pos = "right",
    focusable = false,
    zindex = 250,
    noautocmd = true,
  }
  if valid_win(state.win) then
    opts.noautocmd = nil
    vim.api.nvim_win_set_config(state.win, opts)
  else
    state.win = vim.api.nvim_open_win(buf, false, opts)
    local wo = vim.wo[state.win]
    wo.cursorline = true
    wo.wrap = false
    wo.winhighlight = "Normal:Pmenu,NormalFloat:Pmenu,FloatBorder:WispMuted,CursorLine:PmenuSel"
  end
  pcall(vim.api.nvim_win_set_cursor, state.win, { state.sel, 0 })
end

--- Show `items` for the text from byte column `start` (1-based) to the cursor in `target`.
---@param target integer window being typed in
---@param start integer
---@param items { word: string, menu?: string }[]
---@param title string
function M.show(target, start, items, title)
  if #items == 0 then
    M.hide()
    return
  end
  local same = state.target_win == target and state.start == start and state.row == vim.api.nvim_win_get_cursor(target)[1]
  local keep = same and state.items[state.sel] and state.items[state.sel].word
  state.target_win, state.start, state.items = target, start, items
  state.row = vim.api.nvim_win_get_cursor(target)[1]
  state.sel = 1
  if keep then
    for i, it in ipairs(items) do
      if it.word == keep then
        state.sel = i
        break
      end
    end
  end
  render(title)
end

function M.footer()
  local n = #state.items
  if state.pick then
    return string.format(" %d/%d · type to filter · ⏎ pick · esc cancel ", n > 0 and state.sel or 0, n)
  end
  return string.format(" %d/%d · ⇥ accept · ↑↓ ", state.sel, n)
end

-- Pick mode -------------------------------------------------------------------------------------

local function filter_pick()
  local p = state.pick
  local q = vim.trim(table.concat(vim.api.nvim_buf_get_lines(p.buf, 0, -1, false), " ")):lower()
  local keep = state.items[state.sel] and state.items[state.sel].word
  local items = {}
  for _, it in ipairs(p.all) do
    if q == "" or (it.word .. " " .. (it.menu or "")):lower():find(q, 1, true) then
      items[#items + 1] = it
    end
  end
  state.items, state.sel = items, 1
  for i, it in ipairs(items) do
    if (keep and it.word == keep) or (not keep and it.current) then
      state.sel = i
      break
    end
  end
  render(p.title)
end

--- Offer a command's options in the list above the panel prompt: type to filter, ⏎ picks,
--- esc cancels. Items may set `current = true` to start selected.
---@param items { word: string, menu?: string, current?: boolean }[]
---@param title string
---@param on_choice fun(item: table)
function M.pick(items, title, on_choice)
  local panel = require("wisp.panel")
  panel.open({ focus = "insert" })
  vim.schedule(function()
    local win = panel.prompt_win()
    if not win then
      return
    end
    M.hide()
    vim.api.nvim_set_current_win(win)
    local buf = vim.api.nvim_win_get_buf(win)
    local draft = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    state.pick = { all = items, on_choice = on_choice, title = " " .. title .. " ", buf = buf, draft = draft }
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    state.target_win, state.start, state.row = win, nil, nil
    filter_pick()
    if vim.api.nvim_get_mode().mode:sub(1, 1) ~= "i" then
      vim.cmd("startinsert")
    end
  end)
end

--- Move the selection by `delta` (wraps).
function M.move(delta)
  if not M.visible() or #state.items == 0 then
    return
  end
  state.sel = (state.sel - 1 + delta) % #state.items + 1
  local cfg = vim.api.nvim_win_get_config(state.win)
  cfg.footer = M.footer()
  vim.api.nvim_win_set_config(state.win, cfg)
  pcall(vim.api.nvim_win_set_cursor, state.win, { state.sel, 0 })
end

--- Put the selected item in place of what was typed (plus a space) and close the list.
function M.accept()
  if not M.visible() or not valid_win(state.target_win) then
    return
  end
  local item = state.items[state.sel]
  if state.pick then
    if item then
      local on_choice = state.pick.on_choice
      M.hide()
      vim.schedule(function()
        on_choice(item)
      end)
    end
    return
  end
  local win = state.target_win
  local buf = vim.api.nvim_win_get_buf(win)
  local cursor = vim.api.nvim_win_get_cursor(win)
  M.hide()
  local text = item.word .. " "
  vim.api.nvim_buf_set_text(buf, cursor[1] - 1, state.start - 1, cursor[1] - 1, cursor[2], { text })
  vim.api.nvim_win_set_cursor(win, { cursor[1], state.start - 1 + #text })
end

--- Wire the list into a prompt-like buffer: `refresh(buf)` recomputes the items.
---@param buf integer
---@param refresh fun(buf: integer)
function M.attach(buf, refresh)
  -- This list is the only completion here: keep completion plugins (blink.cmp's path source
  -- fires on `/`, nvim-cmp, mini.completion) and Neovim's own autocomplete out of the way.
  vim.b[buf].completion = false -- blink.cmp and others honour this
  vim.b[buf].minicompletion_disable = true
  vim.bo[buf].autocomplete = false
  local ok, cmp = pcall(require, "cmp")
  if ok and type(cmp.setup) == "table" and cmp.setup.buffer then
    vim.api.nvim_buf_call(buf, function()
      pcall(cmp.setup.buffer, { enabled = false })
    end)
  end
  local function map(lhs, fn, fallback)
    vim.keymap.set("i", lhs, function()
      if M.visible() then
        fn()
      else
        vim.api.nvim_feedkeys(vim.keycode(fallback or lhs), "n", false)
      end
    end, { buffer = buf, silent = true, nowait = true, desc = "wisp: suggestions" })
  end
  map("<Tab>", M.accept)
  map("<C-n>", function()
    M.move(1)
  end)
  map("<C-p>", function()
    M.move(-1)
  end)
  map("<C-e>", M.hide)
  local group = vim.api.nvim_create_augroup("WispSuggest" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "TextChangedI", "CursorMovedI" }, {
    group = group,
    buffer = buf,
    callback = function()
      if state.pick and state.pick.buf == buf then
        filter_pick()
      else
        refresh(buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave", "WinLeave" }, {
    group = group,
    buffer = buf,
    callback = M.hide,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      M.hide()
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
  })
end

return M
