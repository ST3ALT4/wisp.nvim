local M = {}

local uv = vim.uv
local ns = vim.api.nvim_create_namespace("wisp_ui")

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local state = {
  chat_buf = nil,
  prompt_buf = nil,
  chat_win = nil,
  prompt_win = nil,
  source_win = nil,
  source_buf = nil,
  source_range = nil,
  mode = "run",
  running = false,
  status = "ready",
  status_state = "idle", -- "idle" | "running" | "ok" | "error"
  started_ms = nil,
  spinner_timer = nil,
  spinner_idx = 1,
  stream_kind = nil, -- nil | "token" | "thinking" | "raw"
  stream_start_row = nil,
  thinking_blocks = {},
  active_thinking = nil,
  tool_marks = {},
  turn_marks = {},
  on_submit = nil,
  on_stop = nil,
  config = {
    width = nil,
    prompt_height = 4,
    show_thinking = true,
    collapse_thinking = false,
    default_mode = "run",
  },
}

local function escape_stl(text)
  return tostring(text or ""):gsub("%%", "%%%%"):gsub("[\r\n]", " ")
end

local function is_valid_buf(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function is_valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function is_sidebar_buf(buf)
  return buf ~= nil and (buf == state.chat_buf or buf == state.prompt_buf)
end

local function define_highlights()
  local links = {
    WispTitle = "Title",
    WispRule = "FloatBorder",
    WispUserHeader = "DiagnosticInfo",
    WispThinking = "Comment",
    WispToolRunning = "DiagnosticWarn",
    WispToolOk = "DiagnosticOk",
    WispToolErr = "DiagnosticError",
    WispMuted = "Comment",
    WispDiffAdd = "DiffAdd",
    WispDiffDel = "DiffDelete",
    WispDiffHunk = "Title",
  }
  for name, target in pairs(links) do
    vim.api.nvim_set_hl(0, name, { default = true, link = target })
  end
end

define_highlights()

vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("WispUiHighlights", { clear = true }),
  callback = define_highlights,
})

local function sidebar_width()
  if type(state.config.width) == "number" and state.config.width > 20 then
    return math.min(state.config.width, math.max(32, vim.o.columns - 20))
  end
  return math.max(44, math.min(84, math.floor(vim.o.columns * 0.42)))
end

local function capture_source_context(range_opts)
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_get_current_buf()
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg.relative == "" and not is_sidebar_buf(buf) and vim.bo[buf].buftype == "" then
    state.source_win = win
    state.source_buf = buf
  end
  if range_opts and range_opts.range and range_opts.range > 0 then
    state.source_range = {
      bufnr = is_valid_buf(state.source_buf) and state.source_buf or buf,
      line1 = range_opts.line1,
      line2 = range_opts.line2,
    }
  end
end

local function source_label()
  local buf = is_valid_buf(state.source_buf) and state.source_buf or nil
  if not buf then
    return "no file"
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local rel = name ~= "" and vim.fn.fnamemodify(name, ":~:.") or "[No Name]"
  if state.source_range and state.source_range.bufnr == buf then
    return string.format("%s:%d-%d", rel, state.source_range.line1, state.source_range.line2)
  end
  return rel
end

local function update_winbars()
  if is_valid_win(state.chat_win) then
    local badge_hl = "%#WispMuted#"
    local icon = "●"
    if state.status_state == "running" then
      badge_hl = "%#WispToolRunning#"
      icon = SPINNER_FRAMES[state.spinner_idx]
    elseif state.status_state == "ok" then
      badge_hl = "%#WispToolOk#"
      icon = "✓"
    elseif state.status_state == "error" then
      badge_hl = "%#WispToolErr#"
      icon = "✗"
    end
    local elapsed = ""
    if state.running and state.started_ms then
      elapsed = string.format(" (%.1fs)", math.max(0, (uv.hrtime() - state.started_ms) / 1e9))
    end
    vim.wo[state.chat_win].winbar = string.format(
      "%s %s wisp %%#WispMuted#│ %s%s",
      badge_hl,
      icon,
      escape_stl(state.status),
      elapsed
    )
  end

  if is_valid_win(state.prompt_win) then
    local src = escape_stl(source_label())
    vim.wo[state.prompt_win].winbar = string.format(
      "%%#WispTitle# › Prompt %%#WispMuted#[%s] │ %s │ <CR>/<C-s> send  <Tab> mode  q hide",
      escape_stl(state.mode),
      src
    )
  end
end

local function stop_spinner()
  if state.spinner_timer then
    pcall(function()
      state.spinner_timer:stop()
      state.spinner_timer:close()
    end)
    state.spinner_timer = nil
  end
end

local function start_spinner()
  stop_spinner()
  local timer = uv.new_timer()
  state.spinner_timer = timer
  timer:start(
    100,
    100,
    vim.schedule_wrap(function()
      if not state.running then
        stop_spinner()
        return
      end
      state.spinner_idx = (state.spinner_idx % #SPINNER_FRAMES) + 1
      update_winbars()
    end)
  )
end

local function set_status(text, status_state, running)
  state.status = text
  state.status_state = status_state or "idle"
  state.running = running == true
  if state.running then
    state.started_ms = state.started_ms or uv.hrtime()
    start_spinner()
  else
    stop_spinner()
    state.started_ms = nil
  end
  update_winbars()
end

local function with_chat_buf(fn, force_scroll)
  if not is_valid_buf(state.chat_buf) then
    return
  end
  local buf = state.chat_buf
  local old_count = vim.api.nvim_buf_line_count(buf)
  local follow = force_scroll == true
  if not follow and is_valid_win(state.chat_win) then
    local cursor = vim.api.nvim_win_get_cursor(state.chat_win)
    follow = cursor[1] >= old_count
  end

  vim.bo[buf].modifiable = true
  local ok, err = pcall(fn, buf)
  vim.bo[buf].modifiable = false
  if not ok then
    vim.notify("wisp.nvim UI error: " .. tostring(err), vim.log.levels.ERROR)
    return
  end

  if follow and is_valid_win(state.chat_win) then
    local new_count = vim.api.nvim_buf_line_count(buf)
    pcall(vim.api.nvim_win_set_cursor, state.chat_win, { new_count, 0 })
  end
end

local function highlight_lines(buf, start_row, end_row, hl_group)
  if not hl_group or end_row <= start_row then
    return
  end
  for row = start_row, end_row - 1 do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, 0, {
      line_hl_group = hl_group,
      priority = 90,
    })
  end
end

local function append_block(lines, hl_group, force_scroll)
  local start_row
  with_chat_buf(function(buf)
    local count = vim.api.nvim_buf_line_count(buf)
    local first = count == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
    start_row = first and 0 or count
    vim.api.nvim_buf_set_lines(buf, start_row, count, false, lines)
    highlight_lines(buf, start_row, start_row + #lines, hl_group)
  end, force_scroll)
  return start_row
end

local function append_stream_text(text, hl_group)
  with_chat_buf(function(buf)
    local count = vim.api.nvim_buf_line_count(buf)
    local last_row = count - 1
    local last_line = vim.api.nvim_buf_get_lines(buf, last_row, count, false)[1] or ""
    local parts = vim.split(last_line .. text, "\n", { plain = true })
    vim.api.nvim_buf_set_lines(buf, last_row, count, false, parts)
    if hl_group then
      highlight_lines(buf, last_row, last_row + #parts, hl_group)
    end
  end)
end

local function get_mark_row(buf, mark_id)
  if not mark_id then
    return nil
  end
  local pos = vim.api.nvim_buf_get_extmark_by_id(buf, ns, mark_id, {})
  return pos and pos[1] or nil
end

local function render_thinking_block(buf, block)
  local s_row = get_mark_row(buf, block.start_mark)
  local e_row = get_mark_row(buf, block.end_mark)
  if not s_row or not e_row or e_row < s_row then
    return
  end

  local rendered = {}
  if block.collapsed then
    rendered = {
      string.format("  ▸ 💭 thinking (%d lines — press zt to expand)", #block.lines),
    }
  else
    rendered[#rendered + 1] = "  ▾ 💭 thinking (press zt to collapse)"
    for _, l in ipairs(block.lines) do
      rendered[#rendered + 1] = "    " .. l
    end
  end

  vim.api.nvim_buf_clear_namespace(buf, ns, s_row, e_row + 1)
  vim.api.nvim_buf_set_lines(buf, s_row, e_row + 1, false, rendered)
  highlight_lines(buf, s_row, s_row + #rendered, "WispThinking")

  block.start_mark = vim.api.nvim_buf_set_extmark(buf, ns, s_row, 0, {
    id = block.start_mark,
    right_gravity = false,
  })
  block.end_mark = vim.api.nvim_buf_set_extmark(buf, ns, s_row + #rendered - 1, 0, {
    id = block.end_mark,
    right_gravity = true,
  })
end

local function ensure_thinking_block()
  if state.active_thinking then
    return state.active_thinking
  end
  local block = {
    lines = { "" },
    collapsed = false,
    start_mark = nil,
    end_mark = nil,
  }
  with_chat_buf(function(buf)
    local count = vim.api.nvim_buf_line_count(buf)
    local first = count == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
    local row = first and 0 or count
    vim.api.nvim_buf_set_lines(buf, row, count, false, {
      "  ▾ 💭 thinking (press zt to collapse)",
      "    ",
    })
    highlight_lines(buf, row, row + 2, "WispThinking")
    block.start_mark = vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { right_gravity = false })
    block.end_mark = vim.api.nvim_buf_set_extmark(buf, ns, row + 1, 0, { right_gravity = true })
  end)
  table.insert(state.thinking_blocks, block)
  state.active_thinking = block
  return block
end

local function close_active_thinking()
  local block = state.active_thinking
  if not block then
    return
  end
  if state.config.collapse_thinking and not block.collapsed then
    block.collapsed = true
    with_chat_buf(function(buf)
      render_thinking_block(buf, block)
    end)
  end
  state.active_thinking = nil
end

function M.toggle_thinking_at_cursor()
  if not is_valid_buf(state.chat_buf) or #state.thinking_blocks == 0 then
    return
  end
  local cursor_row = is_valid_win(state.chat_win)
      and (vim.api.nvim_win_get_cursor(state.chat_win)[1] - 1)
    or 0

  local target = nil
  local best_start = -1
  for _, block in ipairs(state.thinking_blocks) do
    local s_row = get_mark_row(state.chat_buf, block.start_mark)
    local e_row = get_mark_row(state.chat_buf, block.end_mark)
    if s_row and e_row then
      if cursor_row >= s_row and cursor_row <= e_row then
        target = block
        break
      elseif s_row <= cursor_row and s_row > best_start then
        best_start = s_row
        target = block
      end
    end
  end
  target = target or state.thinking_blocks[#state.thinking_blocks]
  if not target then
    return
  end
  target.collapsed = not target.collapsed
  with_chat_buf(function(buf)
    render_thinking_block(buf, target)
  end)
end

local function jump_turn(delta)
  if not is_valid_win(state.chat_win) or not is_valid_buf(state.chat_buf) then
    return
  end
  local cur_row = vim.api.nvim_win_get_cursor(state.chat_win)[1] - 1
  local rows = {}
  for _, mark_id in ipairs(state.turn_marks) do
    local r = get_mark_row(state.chat_buf, mark_id)
    if r then
      rows[#rows + 1] = r
    end
  end
  if #rows == 0 then
    return
  end
  local target_row
  if delta > 0 then
    for _, r in ipairs(rows) do
      if r > cur_row then
        target_row = r
        break
      end
    end
    target_row = target_row or rows[#rows]
  else
    for i = #rows, 1, -1 do
      if rows[i] < cur_row then
        target_row = rows[i]
        break
      end
    end
    target_row = target_row or rows[1]
  end
  vim.api.nvim_win_set_cursor(state.chat_win, { target_row + 1, 0 })
end

local function open_file_under_cursor()
  local cfile = vim.fn.expand("<cfile>")
  if cfile == "" then
    return
  end
  local target = vim.fn.fnamemodify(cfile, ":p")
  if vim.fn.filereadable(target) ~= 1 then
    return
  end
  if is_valid_win(state.source_win) then
    vim.api.nvim_set_current_win(state.source_win)
    vim.cmd.edit(vim.fn.fnameescape(target))
  else
    vim.cmd("wincmd p")
    vim.cmd.edit(vim.fn.fnameescape(target))
  end
end

local function configure_sidebar_win(win, buf)
  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].spell = false
  vim.wo[win].statuscolumn = ""
  vim.wo[win].winfixwidth = true
end

local function submit_prompt_buf()
  if not is_valid_buf(state.prompt_buf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(state.prompt_buf, 0, -1, false)
  local text = vim.trim(table.concat(lines, "\n"))
  if text == "" then
    return
  end
  vim.api.nvim_buf_set_lines(state.prompt_buf, 0, -1, false, { "" })
  if vim.fn.mode():sub(1, 1) == "i" then
    vim.cmd("stopinsert")
  end
  local ctx = {
    bufnr = is_valid_buf(state.source_buf) and state.source_buf or nil,
    win = is_valid_win(state.source_win) and state.source_win or nil,
    range = state.source_range,
  }
  state.source_range = nil
  update_winbars()
  if type(state.on_submit) == "function" then
    state.on_submit(text, state.mode, ctx)
  end
end

local function setup_chat_keymaps(buf)
  local map_opts = { buf = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", function()
    M.close()
  end, vim.tbl_extend("force", map_opts, { desc = "Hide wisp sidebar" }))
  vim.keymap.set("n", "i", function()
    M.focus_prompt(true)
  end, vim.tbl_extend("force", map_opts, { desc = "Focus wisp prompt" }))
  vim.keymap.set("n", "a", function()
    M.focus_prompt(true)
  end, vim.tbl_extend("force", map_opts, { desc = "Focus wisp prompt" }))
  vim.keymap.set("n", "zt", M.toggle_thinking_at_cursor, vim.tbl_extend("force", map_opts, { desc = "Toggle thinking block" }))
  vim.keymap.set("n", "]]", function()
    jump_turn(1)
  end, vim.tbl_extend("force", map_opts, { desc = "Next wisp turn" }))
  vim.keymap.set("n", "[[", function()
    jump_turn(-1)
  end, vim.tbl_extend("force", map_opts, { desc = "Previous wisp turn" }))
  vim.keymap.set("n", "gf", open_file_under_cursor, vim.tbl_extend("force", map_opts, { desc = "Open file in code window" }))
  vim.keymap.set("n", "<C-c>", function()
    if type(state.on_stop) == "function" then
      state.on_stop()
    end
  end, vim.tbl_extend("force", map_opts, { desc = "Stop active wisp job" }))
end

local function setup_prompt_keymaps(buf)
  local map_opts = { buf = buf, silent = true, nowait = true }
  vim.keymap.set("n", "<CR>", submit_prompt_buf, vim.tbl_extend("force", map_opts, { desc = "Send prompt to wisp" }))
  vim.keymap.set("i", "<C-s>", submit_prompt_buf, vim.tbl_extend("force", map_opts, { desc = "Send prompt to wisp" }))
  vim.keymap.set("i", "<M-CR>", submit_prompt_buf, vim.tbl_extend("force", map_opts, { desc = "Send prompt to wisp" }))
  vim.keymap.set("n", "<Tab>", function()
    M.set_mode(state.mode == "run" and "ask" or "run")
  end, vim.tbl_extend("force", map_opts, { desc = "Toggle run/ask mode" }))
  vim.keymap.set("n", "q", function()
    M.close()
  end, vim.tbl_extend("force", map_opts, { desc = "Hide wisp sidebar" }))
  vim.keymap.set("n", "<C-c>", function()
    if type(state.on_stop) == "function" then
      state.on_stop()
    end
  end, vim.tbl_extend("force", map_opts, { desc = "Stop active wisp job" }))
end

local function ensure_buffers()
  if not is_valid_buf(state.chat_buf) then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "markdown"
    vim.bo[buf].modifiable = false
    pcall(vim.api.nvim_buf_set_name, buf, "wisp://chat")
    pcall(vim.treesitter.start, buf, "markdown")
    setup_chat_keymaps(buf)
    state.chat_buf = buf
  end

  if not is_valid_buf(state.prompt_buf) then
    local pbuf = vim.api.nvim_create_buf(false, true)
    vim.bo[pbuf].buftype = "nofile"
    vim.bo[pbuf].bufhidden = "hide"
    vim.bo[pbuf].swapfile = false
    vim.bo[pbuf].filetype = "markdown"
    pcall(vim.api.nvim_buf_set_name, pbuf, "wisp://prompt")
    setup_prompt_keymaps(pbuf)
    state.prompt_buf = pbuf
  end
end

vim.api.nvim_create_autocmd("BufEnter", {
  group = vim.api.nvim_create_augroup("WispUiContext", { clear = true }),
  callback = function()
    capture_source_context(nil)
    if M.is_open() then
      update_winbars()
    end
  end,
})

function M.configure(opts)
  state.config = vim.tbl_deep_extend("force", state.config, opts or {})
  if state.config.default_mode == "ask" or state.config.default_mode == "run" then
    state.mode = state.config.default_mode
  end
end

function M.set_handlers(handlers)
  state.on_submit = handlers and handlers.on_submit or nil
  state.on_stop = handlers and handlers.on_stop or nil
end

function M.set_mode(mode)
  if mode == "run" or mode == "ask" then
    state.mode = mode
    update_winbars()
  end
end

function M.is_open()
  return is_valid_win(state.chat_win)
end

function M.get_source_context()
  return {
    bufnr = is_valid_buf(state.source_buf) and state.source_buf or nil,
    win = is_valid_win(state.source_win) and state.source_win or nil,
    range = state.source_range,
  }
end

function M.open(opts)
  opts = opts or {}
  local was_in_sidebar = is_sidebar_buf(vim.api.nvim_get_current_buf())
  capture_source_context(opts.range_opts)
  ensure_buffers()

  if not is_valid_win(state.chat_win) then
    local width = sidebar_width()
    vim.cmd(string.format("botright %dvsplit", width))
    local cwin = vim.api.nvim_get_current_win()
    configure_sidebar_win(cwin, state.chat_buf)
    state.chat_win = cwin
  end

  if not is_valid_win(state.prompt_win) then
    vim.api.nvim_set_current_win(state.chat_win)
    local h = tonumber(state.config.prompt_height) or 4
    vim.cmd(string.format("belowright %dsplit", math.max(2, h)))
    local pwin = vim.api.nvim_get_current_win()
    configure_sidebar_win(pwin, state.prompt_buf)
    vim.wo[pwin].winfixheight = true
    state.prompt_win = pwin
  end

  update_winbars()

  if opts.focus_prompt then
    M.focus_prompt(opts.insert)
  elseif was_in_sidebar and is_valid_win(state.prompt_win) then
    vim.api.nvim_set_current_win(state.prompt_win)
  elseif not opts.keep_focus and is_valid_win(state.source_win) then
    vim.api.nvim_set_current_win(state.source_win)
  end
end

function M.focus_prompt(start_insert)
  if not is_valid_win(state.prompt_win) then
    M.open({ focus_prompt = true, insert = start_insert })
    return
  end
  vim.api.nvim_set_current_win(state.prompt_win)
  if start_insert then
    vim.cmd("startinsert!")
  end
end

function M.close()
  if is_valid_win(state.prompt_win) then
    pcall(vim.api.nvim_win_close, state.prompt_win, true)
  end
  state.prompt_win = nil
  if is_valid_win(state.chat_win) then
    pcall(vim.api.nvim_win_close, state.chat_win, true)
  end
  state.chat_win = nil
  if is_valid_win(state.source_win) then
    pcall(vim.api.nvim_set_current_win, state.source_win)
  end
end

function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open({ focus_prompt = true })
  end
end

function M.clear()
  state.thinking_blocks = {}
  state.active_thinking = nil
  state.tool_marks = {}
  state.turn_marks = {}
  state.stream_kind = nil
  state.stream_start_row = nil
  with_chat_buf(function(buf)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  end, true)
  set_status("ready", "idle", false)
end

function M.begin_turn(mode, prompt_text, ctx_label)
  M.open({ keep_focus = false })
  close_active_thinking()
  state.stream_kind = nil
  state.stream_start_row = nil
  state.tool_marks = {}

  local rule = string.rep("─", 48)
  local header = string.format("› %s  (%s)", mode == "ask" and "Ask" or "Run", ctx_label or source_label())
  local lines = { "", rule, header }
  for _, l in ipairs(vim.split(prompt_text, "\n", { plain = true })) do
    lines[#lines + 1] = "  " .. l
  end
  lines[#lines + 1] = ""

  local start_row = append_block(lines, nil, true)
  if start_row and is_valid_buf(state.chat_buf) then
    with_chat_buf(function(buf)
      highlight_lines(buf, start_row + 1, start_row + 2, "WispRule")
      highlight_lines(buf, start_row + 2, start_row + 3, "WispUserHeader")
      local mark_id = vim.api.nvim_buf_set_extmark(buf, ns, start_row + 2, 0, { right_gravity = false })
      state.turn_marks[#state.turn_marks + 1] = mark_id
    end, true)
  end

  set_status(mode == "ask" and "asking…" or "starting…", "running", true)
end

function M.begin_command(title)
  M.open({ keep_focus = false })
  close_active_thinking()
  state.stream_kind = "raw"
  local rule = string.rep("─", 48)
  local start_row = append_block({ "", rule, "› " .. title, "" }, nil, true)
  if start_row and is_valid_buf(state.chat_buf) then
    with_chat_buf(function(buf)
      highlight_lines(buf, start_row + 1, start_row + 2, "WispRule")
      highlight_lines(buf, start_row + 2, start_row + 3, "WispTitle")
    end, true)
  end
  set_status("running " .. title, "running", true)
end

function M.is_raw_stream()
  return state.stream_kind == "raw"
end

function M.append_raw_line(line, hl_group)
  if not is_valid_buf(state.chat_buf) then
    return
  end
  append_block({ line }, hl_group)
end

local function format_stats_footer(stats)
  if type(stats) ~= "table" then
    return nil
  end
  local parts = {}
  if stats.model then
    parts[#parts + 1] = tostring(stats.model)
  end
  if stats.ttft_ms then
    parts[#parts + 1] = string.format("ttft %dms", stats.ttft_ms)
  end
  if stats.decode_tokens and stats.decode_ms and stats.decode_ms > 0 then
    local tps = (stats.decode_tokens * 1000.0) / stats.decode_ms
    parts[#parts + 1] = string.format("%.1f tok/s", tps)
  end
  if stats.prompt_tokens then
    local cache = (stats.cache_hit_tokens and stats.cache_hit_tokens ~= vim.NIL)
        and tostring(stats.cache_hit_tokens)
      or "-"
    parts[#parts + 1] = string.format("prompt %d (cache %s)", stats.prompt_tokens, cache)
  end
  if #parts == 0 then
    return nil
  end
  return "  ─ " .. table.concat(parts, " · ")
end

function M.handle_event(ev)
  local kind = ev.type or ev.kind
  if not kind then
    return
  end

  if kind == "session_started" then
    set_status(string.format("%s · %s", ev.tier or "agent", ev.model or "wisp"), "running", true)
    append_block({
      string.format("  ▸ session · %s · %s", tostring(ev.tier or "?"), tostring(ev.model or "?")),
    }, "WispMuted")
  elseif kind == "profile_computed" then
    local p = type(ev.profile) == "table" and ev.profile or {}
    if p.max_num_ctx or p.inference_threads then
      append_block({
        string.format(
          "  ▸ profile · %st · ctx %s",
          tostring(p.inference_threads or "?"),
          tostring(p.max_num_ctx or "?")
        ),
      }, "WispMuted")
    end
  elseif kind == "delegated" then
    set_status(string.format("%s · %s", tostring(ev.role or "route"), tostring(ev.model or "")), "running", true)
    append_block({
      string.format(
        "  ▸ route  %s · %s (reasoning=%s) %s",
        tostring(ev.role or "?"),
        tostring(ev.model or "?"),
        tostring(ev.reasoning or "?"),
        tostring(ev.reason or "")
      ),
    }, "WispMuted")
  elseif kind == "reasoning_delta" and ev.text then
    if not state.config.show_thinking then
      return
    end
    state.stream_kind = "thinking"
    set_status("thinking…", "running", true)
    local block = ensure_thinking_block()
    local cur = table.concat(block.lines, "\n") .. ev.text
    block.lines = vim.split(cur, "\n", { plain = true })
    with_chat_buf(function(buf)
      render_thinking_block(buf, block)
    end)
  elseif kind == "token_delta" and ev.text then
    close_active_thinking()
    set_status("streaming…", "running", true)
    if state.stream_kind ~= "token" then
      state.stream_kind = "token"
      append_block({ "", "" }, nil)
    end
    append_stream_text(ev.text, nil)
  elseif kind == "tool_call_observed" then
    close_active_thinking()
    state.stream_kind = nil
    local name = tostring(ev.name or "tool")
    set_status("tool " .. name, "running", true)
    local row = append_block({ "", "  ● tool  " .. name }, "WispToolRunning")
    if row and ev.call_id and is_valid_buf(state.chat_buf) then
      with_chat_buf(function(buf)
        state.tool_marks[ev.call_id] = vim.api.nvim_buf_set_extmark(buf, ns, row + 1, 0, {
          right_gravity = false,
        })
      end)
    end
  elseif kind == "edit_proposed" then
    close_active_thinking()
    state.stream_kind = nil
    local applied = ev.applied == true
    local icon = applied and "✓" or "✗"
    local hl = applied and "WispToolOk" or "WispToolErr"
    append_block({
      string.format(
        "  %s edit  %s (%s hunks, %s)",
        icon,
        tostring(ev.file or "?"),
        tostring(ev.hunks or 0),
        applied and "applied" or "rejected"
      ),
    }, hl)
  elseif kind == "tool_result" then
    local name = tostring(ev.name or "tool")
    local suffix = ev.truncated and " (sliced)" or ""
    local summary = tostring(ev.summary or ""):gsub("\n", " ")
    local line = string.format("  ✓ tool  %s%s · %s", name, suffix, summary)
    local mark_id = ev.call_id and state.tool_marks[ev.call_id] or nil
    if mark_id and is_valid_buf(state.chat_buf) then
      with_chat_buf(function(buf)
        local row = get_mark_row(buf, mark_id)
        if row then
          vim.api.nvim_buf_clear_namespace(buf, ns, row, row + 1)
          vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { line })
          highlight_lines(buf, row, row + 1, "WispToolOk")
        else
          vim.api.nvim_buf_set_lines(buf, -1, -1, false, { line })
        end
      end)
      state.tool_marks[ev.call_id] = nil
    else
      append_block({ line }, "WispToolOk")
    end
  elseif kind == "context_compacted" then
    append_block({
      string.format(
        "  ▸ compact  %s turns (%s -> %s tok)",
        tostring(ev.dropped_turns or 0),
        tostring(ev.before_tokens or 0),
        tostring(ev.after_tokens or 0)
      ),
    }, "WispMuted")
  elseif kind == "memory_pressure" then
    append_block({
      string.format(
        "  ! mem  %s MiB free ▸ %s",
        tostring(ev.available_ram_mib or "?"),
        tostring(ev.action_taken or "")
      ),
    }, "WispToolRunning")
  elseif kind == "child_spawned" or kind == "child_waiting" or kind == "child_released" then
    local tag = kind == "child_spawned" and "+child" or (kind == "child_waiting" and "~child" or "-child")
    append_block({
      string.format("  %s %s · %s", tag, tostring(ev.child_id or "?"), tostring(ev.model or "?")),
    }, "WispMuted")
  elseif kind == "inference_completed" then
    close_active_thinking()
    state.stream_kind = nil
    local footer = format_stats_footer(ev.stats)
    if footer then
      append_block({ "", footer }, "WispMuted")
    end
  elseif kind == "session_finished" or kind == "completed" then
    close_active_thinking()
    state.stream_kind = nil
    set_status("done", "ok", false)
  elseif kind == "error" or kind == "failed" then
    close_active_thinking()
    state.stream_kind = nil
    local msg = tostring(ev.message or "unknown error")
    append_block({ "", "  ✗ error: " .. msg }, "WispToolErr")
    set_status("error", "error", false)
  end
end

function M.finish_command(code)
  close_active_thinking()
  state.stream_kind = nil
  if not state.running then
    return
  end
  if code == 0 then
    set_status("done", "ok", false)
  elseif code == 143 or code == 130 then
    append_block({ "", "  ■ stopped" }, "WispMuted")
    set_status("stopped", "idle", false)
  else
    append_block({ "", string.format("  ✗ exited (%d)", code or -1) }, "WispToolErr")
    set_status("error", "error", false)
  end
end

local function open_choice_modal(title, footer, lines, line_hls, on_choice)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  for row, hl in pairs(line_hls or {}) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, 0, {
      line_hl_group = hl,
      priority = 90,
    })
  end

  local width = math.min(math.max(54, math.floor(vim.o.columns * 0.72)), math.max(32, vim.o.columns - 6))
  local height = math.min(math.max(6, #lines + 1), math.max(8, math.floor(vim.o.lines * 0.65)))
  local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "center",
    footer = footer,
    footer_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.wo[win].cursorline = false

  local resolved = false
  local function decide(choice)
    if resolved then
      return
    end
    resolved = true
    if is_valid_win(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    on_choice(choice)
  end

  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if not resolved then
        resolved = true
        on_choice(false)
      end
    end,
  })

  local opts = { buf = buf, silent = true, nowait = true }
  for _, key in ipairs({ "a", "y", "<CR>" }) do
    vim.keymap.set("n", key, function()
      decide(true)
    end, opts)
  end
  for _, key in ipairs({ "d", "n", "q", "<Esc>" }) do
    vim.keymap.set("n", key, function()
      decide(false)
    end, opts)
  end
end

function M.show_diff_modal(file, hunks, on_choice)
  local rel = vim.fn.fnamemodify(file or "", ":.")
  local lines = { "File: " .. rel, "" }
  local hls = { [0] = "WispTitle" }

  for idx, h in ipairs(hunks or {}) do
    local rationale = (h.rationale and h.rationale ~= "") and ("  " .. h.rationale) or ""
    lines[#lines + 1] = string.format("@@ hunk %d (line %d)%s @@", idx, h.start_line or 1, rationale)
    hls[#lines - 1] = "WispDiffHunk"
    for _, old_l in ipairs(h.old_lines or {}) do
      lines[#lines + 1] = "- " .. old_l
      hls[#lines - 1] = "WispDiffDel"
    end
    for _, new_l in ipairs(h.new_lines or {}) do
      lines[#lines + 1] = "+ " .. new_l
      hls[#lines - 1] = "WispDiffAdd"
    end
    lines[#lines + 1] = ""
  end

  open_choice_modal(
    string.format(" wisp diff · %s (%d hunk%s) ", rel, #(hunks or {}), #(hunks or {}) == 1 and "" or "s"),
    " [a] Apply   [d] Deny   [j/k] Scroll ",
    lines,
    hls,
    on_choice
  )
end

function M.show_approval_modal(kind, summary, detail, on_choice)
  local lines = {
    string.format("[%s] %s", kind or "action", summary or ""),
    "",
  }
  local hls = { [0] = "WispUserHeader" }
  for _, l in ipairs(vim.split(detail or "", "\n", { plain = true })) do
    lines[#lines + 1] = l
  end
  open_choice_modal(
    " wisp approval ",
    " [a] Approve   [d] Deny ",
    lines,
    hls,
    on_choice
  )
end

return M
