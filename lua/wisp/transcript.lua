--- The chat transcript (`wisp://chat`).
---
--- Each turn is: the prompt, one activity line that folds everything the agent did (thinking,
--- tools, edits, assistant calls; `za` opens it), then the answer. Model switches, compaction,
--- and errors stay visible outside the fold.
local M = {}

local config = require("wisp.config")

local ns = vim.api.nvim_create_namespace("wisp_transcript")
local ns_head = vim.api.nvim_create_namespace("wisp_transcript_head")
local ns_detail = vim.api.nvim_create_namespace("wisp_transcript_detail")
local ns_hl = vim.api.nvim_create_namespace("wisp_transcript_hl")

local state = {
  buf = nil,
  turn = nil,
}

local function valid_buf(b)
  return b ~= nil and vim.api.nvim_buf_is_valid(b)
end

local function chat_win()
  return require("wisp.panel").chat_win()
end

--- Run `fn(buf)` with the buffer writable; keep following the end if the view was there.
local function edit(fn)
  local buf = M.buf()
  local win = chat_win()
  local follow = true
  if win then
    local last = vim.api.nvim_buf_line_count(buf)
    follow = vim.api.nvim_win_get_cursor(win)[1] >= last - 1 or vim.api.nvim_get_current_win() ~= win
  end
  vim.bo[buf].modifiable = true
  local ok, err = pcall(fn, buf)
  vim.bo[buf].modifiable = false
  if not ok then
    vim.notify("wisp.nvim: " .. tostring(err), vim.log.levels.ERROR)
  end
  if follow and win then
    pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(buf), 0 })
  end
end

local function hl_rows(buf, first, last, group)
  if not group then
    return
  end
  for row = first, last do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns_hl, row, 0, { line_hl_group = group, priority = 90, right_gravity = false })
  end
end

--- Append lines at the end; returns the first new row.
local function append(lines, group)
  local row
  edit(function(buf)
    local count = vim.api.nvim_buf_line_count(buf)
    local empty = count == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
    row = empty and 0 or count
    vim.api.nvim_buf_set_lines(buf, row, -1, false, lines)
    hl_rows(buf, row, row + #lines - 1, group)
  end)
  return row
end

local function mark_row(id)
  if not id or not valid_buf(state.buf) then
    return nil
  end
  local pos = vim.api.nvim_buf_get_extmark_by_id(state.buf, ns, id, {})
  return pos and pos[1]
end

-- Folding ---------------------------------------------------------------------------------------

--- `foldexpr`: an activity line opens a fold; its detail lines are inside it.
function M.foldexpr(lnum)
  local buf = vim.api.nvim_get_current_buf()
  local row = lnum - 1
  if #vim.api.nvim_buf_get_extmarks(buf, ns_head, { row, 0 }, { row, -1 }, { limit = 1 }) > 0 then
    return ">1"
  end
  if #vim.api.nvim_buf_get_extmarks(buf, ns_detail, { row, 0 }, { row, -1 }, { limit = 1 }) > 0 then
    return "1"
  end
  return "0"
end

--- `foldtext`: the activity line itself, plus how much is inside.
function M.foldtext()
  local line = vim.fn.getline(vim.v.foldstart)
  local n = vim.v.foldend - vim.v.foldstart
  if n <= 0 then
    return line
  end
  return string.format("%s   (%d line%s · za)", line, n, n == 1 and "" or "s")
end

function M.setup_window(win)
  local wo = vim.wo[win]
  wo.foldmethod = "expr"
  wo.foldexpr = "v:lua.require'wisp.transcript'.foldexpr(v:lnum)"
  wo.foldtext = "v:lua.require'wisp.transcript'.foldtext()"
  wo.foldlevel = 0
  wo.foldenable = true
  wo.foldminlines = 0
  wo.fillchars = "fold: ,eob: "
  wo.conceallevel = 2
end

function M.scroll_to_end()
  local win = chat_win()
  if win and valid_buf(state.buf) then
    pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(state.buf), 0 })
  end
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
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  pcall(vim.api.nvim_buf_set_name, buf, "wisp://chat")
  pcall(vim.treesitter.start, buf, "markdown")
  local o = { buffer = buf, nowait = true, silent = true }
  local function prompt_insert()
    require("wisp.panel").open({ focus = "insert" })
  end
  vim.keymap.set("n", "i", prompt_insert, vim.tbl_extend("force", o, { desc = "wisp: write a prompt" }))
  vim.keymap.set("n", "a", prompt_insert, vim.tbl_extend("force", o, { desc = "wisp: write a prompt" }))
  vim.keymap.set("n", "q", function()
    require("wisp.panel").close()
  end, vim.tbl_extend("force", o, { desc = "wisp: hide panel" }))
  vim.keymap.set("n", "<C-c>", function()
    require("wisp.job").stop()
  end, vim.tbl_extend("force", o, { desc = "wisp: stop" }))
  state.buf = buf
  return buf
end

-- Turns -----------------------------------------------------------------------------------------

local function new_turn()
  return {
    head = nil, -- extmark (ns) of the activity line
    last = nil, -- extmark (ns) of the last line inside the fold
    tools = {}, -- call_id -> extmark of its line
    counts = { tools = 0, edits = {}, rejected = 0, ran = 0, assistant = 0, failed = 0 },
    think = nil, -- { started = hrtime, last = extmark } while thinking
    think_secs = 0,
    answering = false,
    done = false,
  }
end

--- Start a turn: the prompt and where it came from.
---@param prompt string
---@param ctx string|nil e.g. "lib.rs:10-20"
function M.begin_turn(prompt, ctx)
  local lines = { "" }
  local first = true
  for _, l in ipairs(vim.split(prompt, "\n", { plain = true })) do
    lines[#lines + 1] = (first and "› " or "  ") .. l
    first = false
  end
  if ctx and ctx ~= "" then
    lines[#lines] = lines[#lines] .. "   · " .. ctx
  end
  local row = append(lines, nil)
  edit(function(buf)
    hl_rows(buf, row + 1, row + #lines - 1, "WispUser")
  end)
  state.turn = new_turn()
end

local function header_text(t)
  local parts = {}
  if t.think_secs >= 1 then
    parts[#parts + 1] = string.format("thought %ds", t.think_secs)
  end
  local c = t.counts
  if c.tools > 0 then
    parts[#parts + 1] = string.format("%d tool%s", c.tools, c.tools == 1 and "" or "s")
  end
  if #c.edits > 0 then
    parts[#parts + 1] = "edited " .. table.concat(c.edits, ", ")
  end
  if c.rejected > 0 then
    parts[#parts + 1] = string.format("%d edit%s rejected", c.rejected, c.rejected == 1 and "" or "s")
  end
  if c.ran > 0 then
    parts[#parts + 1] = string.format("ran %d", c.ran)
  end
  if c.assistant > 0 then
    parts[#parts + 1] = string.format("assistant ×%d", c.assistant)
  end
  if c.failed > 0 then
    parts[#parts + 1] = string.format("%d failed", c.failed)
  end
  if #parts == 0 then
    parts[1] = "working"
  end
  local icon = t.done and (c.failed > 0 and "✗" or "✓") or "…"
  return string.format("  ▸ %s %s", table.concat(parts, " · "), icon)
end

local function refresh_header()
  local t = state.turn
  if not t or not t.head then
    return
  end
  local row = mark_row(t.head)
  if not row then
    return
  end
  edit(function(buf)
    vim.api.nvim_buf_set_text(buf, row, 0, row, -1, { header_text(t) })
  end)
end

--- The activity line, created on the first thing the agent does in this turn.
local function ensure_head()
  local t = state.turn
  if not t then
    M.begin_turn("(continued)", nil)
    t = state.turn
  end
  if t.head then
    return t
  end
  edit(function(buf)
    -- Right after the prompt (before any answer text already streamed).
    local row = vim.api.nvim_buf_line_count(buf)
    if t.answering and t.answer_mark then
      row = mark_row(t.answer_mark) or row
    end
    vim.api.nvim_buf_set_lines(buf, row, row, false, { header_text(t) })
    t.head = vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { right_gravity = false })
    t.last = vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { right_gravity = false })
    vim.api.nvim_buf_set_extmark(buf, ns_head, row, 0, { right_gravity = false })
    hl_rows(buf, row, row, "WispActivity")
  end)
  return t
end

--- Add lines inside the current turn's fold; returns the extmark of the first one.
local function detail(lines, group)
  local t = ensure_head()
  local id
  edit(function(buf)
    local row = (mark_row(t.last) or 0) + 1
    vim.api.nvim_buf_set_lines(buf, row, row, false, lines)
    for i = 0, #lines - 1 do
      vim.api.nvim_buf_set_extmark(buf, ns_detail, row + i, 0, { right_gravity = false })
    end
    hl_rows(buf, row, row + #lines - 1, group or "WispMuted")
    id = vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { right_gravity = false })
    vim.api.nvim_buf_set_extmark(buf, ns, row + #lines - 1, 0, { id = t.last, right_gravity = false })
  end)
  return id
end

local function replace_line(id, text, group)
  local row = mark_row(id)
  if not row then
    return
  end
  edit(function(buf)
    vim.api.nvim_buf_set_text(buf, row, 0, row, -1, { text })
    vim.api.nvim_buf_clear_namespace(buf, ns_hl, row, row + 1)
    hl_rows(buf, row, row, group)
  end)
end

--- A line outside the fold that stays visible (switches, compaction, errors).
---@param text string
---@param group? string
function M.note(text, group)
  append({ text }, group or "WispNotice")
end

--- The output of a `/command`, inline in the chat: `› /title` and the lines under it. While a
--- turn is streaming it waits for the turn to end, so it never splits the answer.
---@param title string
---@param lines string[]
---@param group? string highlight for the lines (default WispMuted)
function M.command(title, lines, group)
  if state.turn and not state.turn.done and require("wisp.job").running() then
    state.held = state.held or {}
    state.held[#state.held + 1] = { title, lines, group }
    return
  end
  local block = { "", "› " .. title }
  for _, l in ipairs(lines) do
    block[#block + 1] = "  " .. l
  end
  local row = append(block, nil)
  edit(function(buf)
    hl_rows(buf, row + 1, row + 1, "WispTitle")
    hl_rows(buf, row + 2, row + #block - 1, group or "WispMuted")
  end)
end

local function flush_held()
  local held = state.held
  state.held = nil
  for _, h in ipairs(held or {}) do
    M.command(h[1], h[2], h[3])
  end
end

local function stop_thinking()
  local t = state.turn
  if t and t.think then
    t.think_secs = t.think_secs + math.floor((vim.uv.hrtime() - t.think.started) / 1e9)
    t.think = nil
    refresh_header()
  end
end

local function on_reasoning(text)
  if not config.options.ui.show_thinking then
    return
  end
  local t = ensure_head()
  if not t.think then
    t.think = { started = vim.uv.hrtime() }
    t.think.last = detail({ "    " }, "WispMuted")
  end
  local row = mark_row(t.think.last)
  if not row then
    return
  end
  edit(function(buf)
    local cur = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or "    "
    local parts = vim.split(cur .. text, "\n", { plain = true })
    for i = 2, #parts do
      parts[i] = "    " .. parts[i]
    end
    vim.api.nvim_buf_set_lines(buf, row, row + 1, false, parts)
    -- The first row already has its marks; only the rows a newline added need them.
    for i = 1, #parts - 1 do
      vim.api.nvim_buf_set_extmark(buf, ns_detail, row + i, 0, { right_gravity = false })
    end
    hl_rows(buf, row + 1, row + #parts - 1, "WispMuted")
    local last = row + #parts - 1
    vim.api.nvim_buf_set_extmark(buf, ns, last, 0, { id = t.think.last, right_gravity = false })
    -- While thinking, its text is the end of the fold.
    vim.api.nvim_buf_set_extmark(buf, ns, last, 0, { id = t.last, right_gravity = false })
  end)
end

local function on_token(text)
  stop_thinking()
  local t = state.turn or (function()
    M.begin_turn("(continued)", nil)
    return state.turn
  end)()
  edit(function(buf)
    if not t.answering then
      t.answering = true
      local count = vim.api.nvim_buf_line_count(buf)
      vim.api.nvim_buf_set_lines(buf, count, count, false, { "" })
      t.answer_mark = vim.api.nvim_buf_set_extmark(buf, ns, count, 0, { right_gravity = false })
    end
    local count = vim.api.nvim_buf_line_count(buf)
    local last = vim.api.nvim_buf_get_lines(buf, count - 1, count, false)[1] or ""
    vim.api.nvim_buf_set_lines(buf, count - 1, count, false, vim.split(last .. text, "\n", { plain = true }))
  end)
end

local ASSISTANT_TOOLS = { ask_advisor = true, ask_assistant = true, delegate = true }
local COMMAND_TOOLS = { run_command = true, shell = true, run_shell = true, bash = true }

--- A short hint from tool arguments (path, pattern, command).
local function arg_hint(json)
  local ok, args = pcall(vim.json.decode, json or "")
  if not ok or type(args) ~= "table" then
    return ""
  end
  local v = args.path or args.file or args.pattern or args.query or args.command or args.cmd
  if type(v) == "table" then
    v = table.concat(v, " ")
  end
  if type(v) ~= "string" then
    return ""
  end
  v = v:gsub("\n", " ")
  if #v > 60 then
    v = v:sub(1, 57) .. "…"
  end
  return " " .. v
end

local function first_line(s, max)
  local l = (tostring(s or ""):match("^[^\n]*") or "")
  if max and #l > max then
    l = l:sub(1, max - 1) .. "…"
  end
  return l
end

local function short(key)
  local s = tostring(key or ""):gsub("%-q%d.*$", "")
  s = s:gsub("%.gguf$", "")
  return s
end

--- Render one wisp `--json` event.
---@param ev table
function M.on_event(ev)
  local kind = ev.type or ev.kind
  local verbose = config.options.ui.verbose
  local t = state.turn

  if kind == "token_delta" and ev.text then
    on_token(ev.text)
  elseif kind == "reasoning_delta" and ev.text then
    on_reasoning(ev.text)
  elseif kind == "tool_call_observed" then
    stop_thinking()
    if ASSISTANT_TOOLS[ev.name] then
      return
    end
    t = ensure_head()
    t.counts.tools = t.counts.tools + 1
    if COMMAND_TOOLS[ev.name] then
      t.counts.ran = t.counts.ran + 1
    end
    t.tools[ev.call_id or ""] = detail({ "  ● " .. tostring(ev.name) .. arg_hint(ev.arguments_json) }, "WispRunning")
    refresh_header()
  elseif kind == "tool_result" then
    if ASSISTANT_TOOLS[ev.name] or not t then
      return
    end
    local summary = first_line(ev.summary, 100)
    local failed = summary:match("^tool_") or summary:match("denied") or summary:match("failed")
    if failed then
      t.counts.failed = t.counts.failed + 1
    end
    local line = string.format("  %s %s · %s", failed and "✗" or "✓", tostring(ev.name), summary)
    local id = t.tools[ev.call_id or ""]
    if id then
      replace_line(id, line, failed and "WispErr" or "WispMuted")
    else
      detail({ line }, failed and "WispErr" or "WispMuted")
    end
    refresh_header()
  elseif kind == "edit_proposed" then
    t = ensure_head()
    local name = vim.fn.fnamemodify(tostring(ev.file or "?"), ":t")
    if ev.applied then
      if not vim.tbl_contains(t.counts.edits, name) then
        t.counts.edits[#t.counts.edits + 1] = name
      end
    else
      t.counts.rejected = t.counts.rejected + 1
    end
    detail({
      string.format("  ✎ %s · %s hunk%s · %s", tostring(ev.file), tostring(ev.hunks or 0), ev.hunks == 1 and "" or "s", ev.applied and "applied" or "rejected"),
    }, ev.applied and "WispOk" or "WispErr")
    refresh_header()
  elseif kind == "assistant_started" or kind == "advisor_started" then
    stop_thinking()
    t = ensure_head()
    t.counts.assistant = t.counts.assistant + 1
    local role = ev.works_as == "worker" and "worker" or "thinker"
    local why = ev.trigger == "stuck" and "main is stuck" or (ev.trigger == "delegate" and "task" or "asked")
    t.assistant_line = detail({ string.format("  ● assistant (%s, %s) · %s", role, why, short(ev.model)) }, "WispRunning")
    refresh_header()
    require("wisp.panel").set_status("assistant " .. short(ev.model), "running")
  elseif kind == "assistant_done" or kind == "advisor_consulted" then
    t = ensure_head()
    local role = ev.works_as == "worker" and "worker" or "thinker"
    local answer = vim.trim(tostring(ev.answer or ev.advice or ""))
    if t.assistant_line then
      replace_line(t.assistant_line, string.format("  ✓ assistant (%s) · %s", role, short(ev.model)), "WispMuted")
      t.assistant_line = nil
    end
    if answer ~= "" then
      local lines = {}
      for _, l in ipairs(vim.split(answer, "\n", { plain = true })) do
        lines[#lines + 1] = "    │ " .. l
      end
      detail(lines, "WispMuted")
    end
    require("wisp.panel").set_status("running", "running")
  elseif kind == "model_switched" then
    local from = (ev.from and ev.from ~= "") and (short(ev.from) .. " → ") or ""
    local unloaded = (ev.from and ev.from ~= "") and string.format(" (%s unloaded)", short(ev.from)) or ""
    M.note(string.format("  ↻ %s: %s%s%s", tostring(ev.role), from, short(ev.to), unloaded), "WispNotice")
  elseif kind == "context_compacted" then
    M.note(
      string.format(
        "  ↻ compacted %s message%s · %s → %s tokens",
        tostring(ev.dropped_turns or 0),
        ev.dropped_turns == 1 and "" or "s",
        tostring(ev.before_tokens or "?"),
        tostring(ev.after_tokens or "?")
      ),
      "WispNotice"
    )
  elseif kind == "memory_pressure" then
    M.note(string.format("  ! low memory: %s MiB free · %s", tostring(ev.available_ram_mib or "?"), tostring(ev.action_taken or "")), "WispRunning")
  elseif kind == "inference_completed" then
    stop_thinking()
    local st = type(ev.stats) == "table" and ev.stats or {}
    local parts = { short(st.model) }
    if st.decode_tokens and st.decode_ms and st.decode_ms > 0 then
      parts[#parts + 1] = string.format("%.1f tok/s", st.decode_tokens * 1000 / st.decode_ms)
    end
    if st.ttft_ms then
      parts[#parts + 1] = string.format("ttft %dms", st.ttft_ms)
    end
    if st.prompt_tokens then
      parts[#parts + 1] = string.format("ctx %s", st.prompt_tokens >= 1000 and string.format("%.1fk", st.prompt_tokens / 1000) or tostring(st.prompt_tokens))
    end
    append({ "  ─ " .. table.concat(parts, " · ") }, "WispMuted")
  elseif kind == "session_finished" or kind == "completed" then
    M.finish(true)
  elseif kind == "error" or kind == "failed" then
    stop_thinking()
    M.note("  ✗ " .. tostring(ev.message or "error"), "WispErr")
  elseif verbose then
    local line
    if kind == "session_started" then
      line = string.format("  session · %s · %s", tostring(ev.role or ev.tier or "main"), short(ev.model))
    elseif kind == "profile_computed" then
      local p = type(ev.profile) == "table" and ev.profile or {}
      line = string.format("  profile · %s threads · ctx %s", tostring(p.inference_threads or "?"), tostring(p.max_num_ctx or "?"))
    elseif kind == "delegated" then
      line = string.format("  route · %s · %s (%s) %s", tostring(ev.role), short(ev.model), tostring(ev.reasoning), tostring(ev.reason or ""))
    elseif kind == "child_spawned" then
      line = string.format("  server up · %s · %s", tostring(ev.role or ev.child_id), short(ev.model))
    elseif kind == "child_waiting" then
      line = string.format("  server kept · %s · %s", short(ev.model), M.after_label(ev.lifeline))
    elseif kind == "child_released" then
      line = string.format("  server unloaded · %s · %s", short(ev.model), tostring(ev.reason or ""))
    elseif kind == "notice" and ev.text then
      line = "  " .. tostring(ev.text)
    end
    if line then
      detail({ line }, "WispMuted")
    end
  end
end

--- Describe a `ChildLifelinePolicy` in the words `wisp.setup` uses for `after`.
---@param lifeline any
---@return string
function M.after_label(lifeline)
  if lifeline == "free_immediately" or lifeline == "free" then
    return "unload"
  elseif lifeline == "wait_for_user" then
    return "keep"
  elseif type(lifeline) == "table" and type(lifeline.idle_ttl) == "table" then
    return string.format("keep_warm %ss", tostring(lifeline.idle_ttl.secs or "?"))
  end
  return tostring(lifeline or "?")
end

--- Mark the turn finished (`ok` = the run ended normally).
---@param ok boolean
function M.finish(ok)
  stop_thinking()
  local t = state.turn
  if t and not t.done then
    t.done = true
    if not ok then
      t.counts.failed = math.max(1, t.counts.failed)
    end
    refresh_header()
  end
  flush_held()
end

--- An inline review started in the code window.
function M.note_review(file, hunks)
  detail({
    string.format("  ✎ %s · %d hunk%s · reviewing in the buffer: ga accept · gr reject · gA/gR all", vim.fn.fnamemodify(file, ":~:."), hunks, hunks == 1 and "" or "s"),
  }, "WispRunning")
end

--- Raw text (stderr lines that are not events).
function M.raw(text, group)
  if state.turn and state.turn.head then
    detail({ "  " .. text }, group or "WispMuted")
  else
    append({ "  " .. text }, group or "WispMuted")
  end
end

--- Clear the transcript (a new chat).
function M.clear()
  state.turn, state.held = nil, nil
  if valid_buf(state.buf) then
    edit(function(buf)
      for _, n in ipairs({ ns, ns_head, ns_detail, ns_hl }) do
        vim.api.nvim_buf_clear_namespace(buf, n, 0, -1)
      end
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
    end)
  end
end

--- Plain text of the transcript (for tests and copying).
function M.text()
  if not valid_buf(state.buf) then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(state.buf, 0, -1, false), "\n")
end

return M
