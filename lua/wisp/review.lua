--- Reviewing what wisp wants to change: edits inline in the real buffer (accept or reject each
--- hunk), and a small prompt for commands that need approval.
local M = {}

local config = require("wisp.config")
local ns = vim.api.nvim_create_namespace("wisp_review")

local function normalize_path(path)
  local abs = vim.fn.fnamemodify(path, ":p")
  return vim.uv.fs_realpath(abs) or abs
end

--- Write all hunks to the file (through its buffer when it is loaded).
local function apply_hunks_on_disk_or_buf(file, hunks)
  local abs = vim.fn.fnamemodify(file, ":p")
  local target = normalize_path(abs)
  local bufnr = nil
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local bname = vim.api.nvim_buf_get_name(b)
    if vim.api.nvim_buf_is_loaded(b) and bname ~= "" and normalize_path(bname) == target then
      bufnr = b
      break
    end
  end

  local is_new_file = not bufnr and vim.fn.filereadable(abs) == 0
  if is_new_file and #hunks == 1 and #(hunks[1].old_lines or {}) == 0 and (hunks[1].start_line or 1) == 1 then
    vim.fn.mkdir(vim.fn.fnamemodify(abs, ":h"), "p")
    vim.fn.writefile(hunks[1].new_lines or {}, abs)
    return true
  end

  -- Apply hunks from bottom to top so earlier line numbers stay stable.
  local sorted = vim.deepcopy(hunks)
  table.sort(sorted, function(a, b)
    return (a.start_line or 1) > (b.start_line or 1)
  end)

  if bufnr then
    for _, h in ipairs(sorted) do
      local start0 = math.max(0, (h.start_line or 1) - 1)
      local old_len = #(h.old_lines or {})
      local line_count = vim.api.nvim_buf_line_count(bufnr)
      local end0 = math.min(line_count, start0 + old_len)
      local clamped_start = math.min(start0, line_count)
      vim.api.nvim_buf_set_lines(bufnr, clamped_start, end0, false, h.new_lines or {})
    end
    vim.api.nvim_buf_call(bufnr, function()
      vim.cmd("silent! write")
    end)
    return true
  end

  local lines = vim.fn.filereadable(abs) == 1 and vim.fn.readfile(abs) or {}
  for _, h in ipairs(sorted) do
    local start0 = math.max(0, (h.start_line or 1) - 1)
    local old_len = #(h.old_lines or {})
    for _ = 1, old_len do
      table.remove(lines, start0 + 1)
    end
    for idx, nl in ipairs(h.new_lines or {}) do
      table.insert(lines, start0 + idx, nl)
    end
  end
  vim.fn.mkdir(vim.fn.fnamemodify(abs, ":h"), "p")
  vim.fn.writefile(lines, abs)
  return true
end


M.apply_all = apply_hunks_on_disk_or_buf

local function has_ui()
  return #vim.api.nvim_list_uis() > 0
end

local function rel(file)
  return vim.fn.fnamemodify(file or "", ":~:.")
end

--- A floating yes/no box anchored to the bottom of the wisp panel (or the editor).
---@param title string
---@param lines string[]
---@param hls table<integer, string> 0-based row -> highlight group
---@param footer string
---@param on_choice fun(ok: boolean)
local function choice_float(title, lines, hls, footer, on_choice)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for row, hl in pairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, 0, { line_hl_group = hl })
  end

  local panel = require("wisp.panel").chat_win()
  local width, height
  local win_opts = {
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "left",
    footer = footer,
    footer_pos = "right",
  }
  if panel and vim.api.nvim_win_is_valid(panel) then
    local pw = vim.api.nvim_win_get_width(panel)
    local ph = vim.api.nvim_win_get_height(panel)
    width = math.max(30, math.min(pw - 4, 100))
    height = math.max(1, math.min(#lines, ph - 2))
    win_opts.relative = "win"
    win_opts.win = panel
    win_opts.row = math.max(0, ph - height - 2)
    win_opts.col = 1
  else
    width = math.max(30, math.min(vim.o.columns - 6, 100))
    height = math.max(1, math.min(#lines, math.floor(vim.o.lines * 0.5)))
    win_opts.relative = "editor"
    win_opts.row = math.max(0, vim.o.lines - height - 4)
    win_opts.col = math.floor((vim.o.columns - width) / 2)
  end
  win_opts.width = width
  win_opts.height = height
  local win = vim.api.nvim_open_win(buf, true, win_opts)
  vim.wo[win].wrap = true

  local decided = false
  local function decide(ok)
    if decided then
      return
    end
    decided = true
    pcall(vim.api.nvim_win_close, win, true)
    on_choice(ok)
  end
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      decide(false)
    end,
  })
  local o = { buffer = buf, nowait = true, silent = true }
  for _, k in ipairs({ "y", "a", "<CR>" }) do
    vim.keymap.set("n", k, function()
      decide(true)
    end, o)
  end
  for _, k in ipairs({ "n", "d", "q", "<Esc>" }) do
    vim.keymap.set("n", k, function()
      decide(false)
    end, o)
  end
end

--- Ask about a command (or other action) wisp wants to run.
---@param kind string|nil
---@param summary string|nil
---@param detail string|nil
---@param done fun(approved: boolean)
function M.approve(kind, summary, detail, done)
  local opts = config.options
  if type(opts.on_approval) == "function" then
    return done(opts.on_approval(kind, summary, detail) == true)
  end
  if opts.auto_approve then
    return done(true)
  end
  if not has_ui() then
    return done(false)
  end
  local lines = { string.format("%s: %s", kind or "action", summary or "") }
  for _, l in ipairs(vim.split(detail or "", "\n", { plain = true })) do
    if l ~= "" then
      lines[#lines + 1] = "  " .. l
    end
  end
  require("wisp.panel").set_status("waiting for approval", "running")
  choice_float(" wisp wants to run ", lines, { [0] = "WispTitle" }, " y approve · n deny ", done)
end

--- One review in progress (wisp proposes one file at a time).
local active = nil

local REVIEW_KEYS = { "ga", "gr", "gA", "gR", "]c", "[c" }

local function hunk_rows(r, h)
  local pos = vim.api.nvim_buf_get_extmark_by_id(r.buf, ns, h.mark, {})
  if not pos or not pos[1] then
    return nil
  end
  return pos[1], pos[1] + h.len
end

local function pending(r)
  local out = {}
  for _, h in ipairs(r.hunks) do
    if h.state == "pending" then
      out[#out + 1] = h
    end
  end
  return out
end

local function clear_marks(r, h)
  for _, id in ipairs(h.marks) do
    pcall(vim.api.nvim_buf_del_extmark, r.buf, ns, id)
  end
  h.marks = {}
end

local function draw_hunk(r, h)
  clear_marks(r, h)
  local row = hunk_rows(r, h)
  if not row then
    return
  end
  local virt = {}
  for _, l in ipairs(h.old_lines) do
    virt[#virt + 1] = { { "- " .. l, "WispDiffDel" } }
  end
  local label = string.format(" wisp hunk %d/%d  ga accept · gr reject · gA/gR all ", h.index, #r.hunks)
  local first = {
    virt_text = { { label, "WispReviewHint" } },
    virt_text_pos = "eol",
    sign_text = "┃",
    sign_hl_group = "WispDiffHunk",
  }
  if #virt > 0 then
    first.virt_lines = virt
    first.virt_lines_above = true
  end
  local row_max = vim.api.nvim_buf_line_count(r.buf) - 1
  h.marks[#h.marks + 1] = vim.api.nvim_buf_set_extmark(r.buf, ns, math.min(row, row_max), 0, first)
  for i = 0, h.len - 1 do
    if row + i <= row_max then
      h.marks[#h.marks + 1] = vim.api.nvim_buf_set_extmark(r.buf, ns, row + i, 0, {
        line_hl_group = "WispDiffAdd",
        sign_text = "┃",
        sign_hl_group = "WispDiffAdd",
      })
    end
  end
end

local function finish(r)
  active = nil
  for _, k in ipairs(REVIEW_KEYS) do
    pcall(vim.keymap.del, "n", k, { buffer = r.buf })
  end
  for _, h in ipairs(r.hunks) do
    pcall(vim.api.nvim_buf_del_extmark, r.buf, ns, h.mark)
  end
  vim.api.nvim_buf_clear_namespace(r.buf, ns, 0, -1)
  local accepted, rejected = 0, 0
  for _, h in ipairs(r.hunks) do
    if h.state == "accepted" then
      accepted = accepted + 1
    else
      rejected = rejected + 1
    end
  end
  if accepted > 0 then
    vim.api.nvim_buf_call(r.buf, function()
      vim.cmd("silent! write")
    end)
  elseif not r.was_modified then
    -- Everything was rejected: the text is back as it was, so is the modified flag.
    vim.bo[r.buf].modified = false
  end
  require("wisp.panel").set_status("running", "running")
  r.done(accepted > 0, accepted > 0 and rejected > 0)
end

local function decide(h, accept)
  local r = active
  if not r or h.state ~= "pending" then
    return
  end
  local s, e = hunk_rows(r, h)
  if not accept and s then
    vim.api.nvim_buf_set_lines(r.buf, s, e, false, h.old_lines)
  end
  clear_marks(r, h)
  h.state = accept and "accepted" or "rejected"
  if #pending(r) == 0 then
    finish(r)
  end
end

local function hunk_at_cursor()
  local r = active
  if not r then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local best, best_dist
  for _, h in ipairs(pending(r)) do
    local s, e = hunk_rows(r, h)
    if s then
      local dist = (row >= s and row < math.max(e, s + 1)) and 0 or math.min(math.abs(row - s), math.abs(row - e))
      if not best or dist < best_dist then
        best, best_dist = h, dist
      end
    end
  end
  return best
end

local function jump(delta)
  local r = active
  if not r then
    return
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local rows = {}
  for _, h in ipairs(pending(r)) do
    local s = hunk_rows(r, h)
    if s then
      rows[#rows + 1] = s
    end
  end
  table.sort(rows)
  local target
  if delta > 0 then
    for _, s in ipairs(rows) do
      if s > row then
        target = s
        break
      end
    end
    target = target or rows[1]
  else
    for i = #rows, 1, -1 do
      if rows[i] < row then
        target = rows[i]
        break
      end
    end
    target = target or rows[#rows]
  end
  if target then
    vim.api.nvim_win_set_cursor(0, { target + 1, 0 })
  end
end

--- The review in progress, if any: `{ file, pending }`.
---@return table|nil
function M.active()
  if not active then
    return nil
  end
  return { file = active.file, pending = #pending(active), total = #active.hunks }
end

--- Accept (true) or reject (false) the hunk at the cursor, or all pending hunks (`all`).
---@param accept boolean
---@param all? boolean
function M.resolve(accept, all)
  local r = active
  if not r then
    return
  end
  if all then
    for _, h in ipairs(pending(r)) do
      decide(h, accept)
    end
  else
    local h = hunk_at_cursor()
    if h then
      decide(h, accept)
    end
  end
end

local function review_inline(file, hunks, done)
  local abs = vim.fn.fnamemodify(file, ":p")
  local target = normalize_path(abs)
  local buf
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(b)
    if name ~= "" and normalize_path(name) == target then
      buf = b
      break
    end
  end
  if not buf then
    if vim.fn.filereadable(abs) == 0 then
      vim.fn.mkdir(vim.fn.fnamemodify(abs, ":h"), "p")
      vim.fn.writefile({}, abs)
    end
    buf = vim.fn.bufadd(abs)
  end
  vim.fn.bufload(buf)
  require("wisp.panel").show_in_code_window(buf)

  local r = { buf = buf, file = file, done = done, hunks = {}, was_modified = vim.bo[buf].modified }
  local sorted = {}
  for i, h in ipairs(hunks) do
    sorted[#sorted + 1] = { src = h, index = i }
  end
  table.sort(sorted, function(a, b)
    return (a.src.start_line or 1) < (b.src.start_line or 1)
  end)
  local offset = 0
  for _, item in ipairs(sorted) do
    local h = item.src
    local old = h.old_lines or {}
    local new = h.new_lines or {}
    local count = vim.api.nvim_buf_line_count(buf)
    local s = math.min(math.max(0, (h.start_line or 1) - 1 + offset), count)
    local e = math.min(s + #old, count)
    -- Keep the exact text being replaced, so rejecting restores it.
    local before = vim.api.nvim_buf_get_lines(buf, s, e, false)
    vim.api.nvim_buf_set_lines(buf, s, e, false, new)
    offset = offset + #new - (e - s)
    local entry = {
      index = item.index,
      old_lines = before,
      len = #new,
      state = "pending",
      marks = {},
    }
    entry.mark = vim.api.nvim_buf_set_extmark(buf, ns, s, 0, { right_gravity = false })
    r.hunks[#r.hunks + 1] = entry
  end
  active = r
  for _, h in ipairs(r.hunks) do
    draw_hunk(r, h)
  end

  local o = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set("n", "ga", function()
    M.resolve(true)
  end, vim.tbl_extend("force", o, { desc = "wisp: accept hunk" }))
  vim.keymap.set("n", "gr", function()
    M.resolve(false)
  end, vim.tbl_extend("force", o, { desc = "wisp: reject hunk" }))
  vim.keymap.set("n", "gA", function()
    M.resolve(true, true)
  end, vim.tbl_extend("force", o, { desc = "wisp: accept all hunks" }))
  vim.keymap.set("n", "gR", function()
    M.resolve(false, true)
  end, vim.tbl_extend("force", o, { desc = "wisp: reject all hunks" }))
  vim.keymap.set("n", "]c", function()
    jump(1)
  end, vim.tbl_extend("force", o, { desc = "wisp: next hunk" }))
  vim.keymap.set("n", "[c", function()
    jump(-1)
  end, vim.tbl_extend("force", o, { desc = "wisp: previous hunk" }))

  local first = r.hunks[1] and hunk_rows(r, r.hunks[1])
  for _, h in ipairs(r.hunks) do
    local s = hunk_rows(r, h)
    if s and (not first or s < first) then
      first = s
    end
  end
  if first then
    pcall(vim.api.nvim_win_set_cursor, 0, { first + 1, 0 })
  end
  require("wisp.transcript").note_review(file, #hunks)
  require("wisp.panel").set_status(string.format("review %s · ga/gr", rel(file)), "running")
end

--- Show a change wisp proposes and report the decision.
---@param file string
---@param hunks table[]
---@param auto_approve boolean
---@param done fun(applied: boolean, edited: boolean)
function M.propose(file, hunks, auto_approve, done)
  local opts = config.options
  if type(opts.on_diff_proposal) == "function" then
    return done(opts.on_diff_proposal(file, hunks, auto_approve) == true, false)
  end
  if auto_approve or opts.auto_approve then
    return done(apply_hunks_on_disk_or_buf(file, hunks), false)
  end
  if not has_ui() or #hunks == 0 then
    return done(false, false)
  end
  if active then
    -- One at a time: finish the current review first.
    return done(false, false)
  end
  if opts.review.inline then
    local ok, err = pcall(review_inline, file, hunks, done)
    if ok then
      return
    end
    vim.notify("wisp: inline review failed, asking per file: " .. tostring(err), vim.log.levels.WARN)
  end
  local lines, hls = {}, {}
  for _, h in ipairs(hunks) do
    hls[#lines] = "WispDiffHunk"
    lines[#lines + 1] = string.format("@@ line %d %s", h.start_line or 1, h.rationale or "")
    for _, l in ipairs(h.old_lines or {}) do
      hls[#lines] = "WispDiffDel"
      lines[#lines + 1] = "- " .. l
    end
    for _, l in ipairs(h.new_lines or {}) do
      hls[#lines] = "WispDiffAdd"
      lines[#lines + 1] = "+ " .. l
    end
  end
  choice_float(" wisp edit · " .. rel(file) .. " ", lines, hls, " y apply · n reject ", function(ok)
    done(ok and apply_hunks_on_disk_or_buf(file, hunks) or false, false)
  end)
end

return M
