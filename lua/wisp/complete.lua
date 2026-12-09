-- Inline FIM completion (ghost text) from a small local model served by llama-server `/infill`.
-- The server is a normal wisp model: `models.fim = { file = "...coder-1.5b...gguf", preload = false }`;
-- its endpoint comes from `wisp --json server cmd fim` and it is started on demand.
local M = {}

local uv = vim.uv
local cfg = require("wisp.config")

local ns = vim.api.nvim_create_namespace("wisp_complete")

local st = {
  enabled = nil,
  endpoint = nil,
  resolving = false,
  start_tried = false,
  seq = 0,
  job = nil,
  timer = nil,
  sugg = nil, -- { buf, row, col, lines }
}

local function opts()
  return cfg.options.complete
end

function M.is_enabled()
  if st.enabled ~= nil then
    return st.enabled
  end
  local o = opts()
  if o.enabled ~= nil then
    return o.enabled
  end
  return o.model ~= nil or o.url ~= nil
end

-- ---------------------------------------------------------------------------
-- Endpoint

local function resolve_endpoint(cb)
  if st.endpoint then
    return cb(st.endpoint)
  end
  local o = opts()
  if o.url then
    st.endpoint = o.url
    return cb(st.endpoint)
  end
  if not o.model or st.resolving then
    return cb(nil)
  end
  st.resolving = true
  vim.system({ cfg.options.wisp_bin or "wisp", "--json", "server", "cmd", o.model }, { text = true }, function(res)
    vim.schedule(function()
      st.resolving = false
      local ok, report = pcall(vim.json.decode, res.stdout or "")
      if res.code == 0 and ok and type(report) == "table" and type(report.endpoint) == "string" then
        st.endpoint = report.endpoint
        cb(st.endpoint)
      else
        vim.notify(
          string.format("wisp: no FIM endpoint for models.%s: %s", o.model, vim.trim(res.stderr or "")),
          vim.log.levels.WARN
        )
        st.enabled = false
        cb(nil)
      end
    end)
  end)
end

--- curl argv for `path` on `endpoint` (`unix:///x.sock` or `http(s)://host:port`). Pure.
function M.curl_args(endpoint, path, body, max_time)
  local args = { "curl", "-sS", "--max-time", tostring(max_time or 3) }
  local url
  local sock = endpoint:match("^unix://(.+)$") or endpoint:match("^http%+unix://(.+)$")
  if sock then
    vim.list_extend(args, { "--unix-socket", sock })
    url = "http://localhost" .. path
  else
    url = endpoint:gsub("/+$", "") .. path
  end
  if body then
    vim.list_extend(args, { "-H", "Content-Type: application/json", "--data-binary", "@-" })
  end
  args[#args + 1] = url
  return args
end

local function start_server()
  local o = opts()
  if st.start_tried or not o.auto_start or not o.model then
    return
  end
  st.start_tried = true
  vim.notify("wisp: starting FIM server (models." .. o.model .. ")")
  vim.system({ cfg.options.wisp_bin or "wisp", "server", "start", o.model }, { text = true }, function(res)
    if res.code ~= 0 then
      vim.schedule(function()
        vim.notify("wisp: FIM server failed to start: " .. vim.trim(res.stderr or ""), vim.log.levels.WARN)
      end)
    end
  end)
end

-- ---------------------------------------------------------------------------
-- Request / response

--- `/infill` body for cursor (row 0-based, col byte offset) in `buf`. Pure.
function M.build_request(buf, row, col)
  local o = opts()
  local first = math.max(0, row - o.max_prefix_lines)
  local above = vim.api.nvim_buf_get_lines(buf, first, row, false)
  local cur = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local below = vim.api.nvim_buf_get_lines(buf, row + 1, row + 1 + o.max_suffix_lines, false)
  return {
    input_prefix = #above > 0 and (table.concat(above, "\n") .. "\n") or "",
    prompt = cur:sub(1, col),
    input_suffix = cur:sub(col + 1) .. "\n" .. table.concat(below, "\n"),
    n_predict = o.n_predict,
    t_max_predict_ms = o.t_max_predict_ms,
    cache_prompt = true,
    top_k = 40,
    top_p = 0.99,
    samplers = { "top_k", "top_p", "infill" },
    stream = false,
  }
end

--- Suggestion lines from an `/infill` response (nil when empty/whitespace). Pure.
function M.parse_response(text)
  local ok, res = pcall(vim.json.decode, text or "")
  if not ok or type(res) ~= "table" or type(res.content) ~= "string" then
    return nil
  end
  local lines = vim.split(res.content, "\n", { plain = true })
  while #lines > 1 and vim.trim(lines[#lines]) == "" do
    table.remove(lines)
  end
  if vim.trim(table.concat(lines, "\n")) == "" then
    return nil
  end
  return lines
end

-- ---------------------------------------------------------------------------
-- Ghost text

function M.clear()
  if st.sugg and vim.api.nvim_buf_is_valid(st.sugg.buf) then
    vim.api.nvim_buf_clear_namespace(st.sugg.buf, ns, 0, -1)
  end
  st.sugg = nil
end

function M.visible()
  return st.sugg ~= nil
end

function M._show(buf, row, col, lines)
  M.clear()
  local virt_lines = {}
  for i = 2, #lines do
    virt_lines[#virt_lines + 1] = { { lines[i], "WispGhost" } }
  end
  vim.api.nvim_buf_set_extmark(buf, ns, row, col, {
    virt_text = { { lines[1], "WispGhost" } },
    virt_text_pos = "inline",
    virt_lines = #virt_lines > 0 and virt_lines or nil,
    hl_mode = "combine",
  })
  st.sugg = { buf = buf, row = row, col = col, lines = lines }
end

--- Accept the whole suggestion (or only its first line).
function M.accept(first_line_only)
  local s = st.sugg
  if not s or not vim.api.nvim_buf_is_valid(s.buf) then
    return
  end
  M.clear()
  local lines = first_line_only and { s.lines[1] } or s.lines
  vim.api.nvim_buf_set_text(s.buf, s.row, s.col, s.row, s.col, lines)
  local end_row = s.row + #lines - 1
  local end_col = (#lines == 1 and s.col or 0) + #lines[#lines]
  pcall(vim.api.nvim_win_set_cursor, 0, { end_row + 1, end_col })
end

local function cancel_job()
  if st.job then
    pcall(function()
      st.job:kill(9)
    end)
    st.job = nil
  end
end

local function eligible(buf)
  if not M.is_enabled() or vim.bo[buf].buftype ~= "" or vim.b[buf].wisp_complete == false then
    return false
  end
  if vim.tbl_contains(opts().filetypes_exclude or {}, vim.bo[buf].filetype) then
    return false
  end
  return vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf)) <= 1024 * 1024
end

--- Request a suggestion at the cursor now.
function M.request()
  local buf = vim.api.nvim_get_current_buf()
  if not eligible(buf) or not vim.api.nvim_get_mode().mode:match("^i") then
    return
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row, col = cursor[1] - 1, cursor[2]
  st.seq = st.seq + 1
  local seq = st.seq
  cancel_job()
  resolve_endpoint(function(endpoint)
    if not endpoint or seq ~= st.seq then
      return
    end
    local body = vim.json.encode(M.build_request(buf, row, col))
    local job
    job = vim.system(M.curl_args(endpoint, "/infill", body, 3), { text = true, stdin = body }, function(res)
      vim.schedule(function()
        if st.job == job then
          st.job = nil
        end
        if res.code ~= 0 then
          if res.code == 7 or (res.stderr or ""):match("[Cc]ouldn't connect") then
            start_server()
          end
          return
        end
        if seq ~= st.seq or vim.api.nvim_get_current_buf() ~= buf then
          return
        end
        local c = vim.api.nvim_win_get_cursor(0)
        if c[1] - 1 ~= row or c[2] ~= col or not vim.api.nvim_get_mode().mode:match("^i") then
          return
        end
        local lines = M.parse_response(res.stdout)
        if lines then
          M._show(buf, row, col, lines)
        end
      end)
    end)
    st.job = job
  end)
end

local function schedule_request()
  M.clear()
  if not st.timer then
    st.timer = uv.new_timer()
  end
  st.timer:stop()
  st.timer:start(opts().debounce_ms or 150, 0, vim.schedule_wrap(M.request))
end

-- ---------------------------------------------------------------------------
-- Setup

local function map_accept(lhs, first_line_only)
  if not lhs or lhs == "" then
    return
  end
  vim.keymap.set("i", lhs, function()
    if M.visible() then
      vim.schedule(function()
        M.accept(first_line_only)
      end)
      return ""
    end
    return vim.api.nvim_replace_termcodes(lhs, true, false, true)
  end, { expr = true, replace_keycodes = false, desc = "wisp: accept completion" })
end

function M.setup()
  vim.api.nvim_set_hl(0, "WispGhost", { link = "Comment", default = true })
  local group = vim.api.nvim_create_augroup("WispComplete", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChangedI", "CursorMovedI" }, {
    group = group,
    callback = function(ev)
      if eligible(ev.buf) then
        schedule_request()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, {
    group = group,
    callback = function()
      st.seq = st.seq + 1
      cancel_job()
      M.clear()
    end,
  })
  local keys = opts().keys or {}
  map_accept(keys.accept, false)
  map_accept(keys.accept_line, true)
end

--- `:WispComplete [toggle|enable|disable|status]`
function M.command(arg)
  arg = vim.trim(arg or "")
  if arg == "" or arg == "toggle" then
    st.enabled = not M.is_enabled()
  elseif arg == "enable" then
    st.enabled = true
  elseif arg == "disable" then
    st.enabled = false
  elseif arg ~= "status" then
    return vim.notify("wisp: :WispComplete [toggle|enable|disable|status]", vim.log.levels.WARN)
  end
  if not M.is_enabled() then
    M.clear()
  end
  vim.notify(string.format("wisp completion %s%s", M.is_enabled() and "on" or "off", st.endpoint and (" · " .. st.endpoint) or ""))
end

--- Endpoint resolved so far (for :checkhealth).
function M.endpoint()
  return st.endpoint
end

return M
