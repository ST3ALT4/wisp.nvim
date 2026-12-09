-- IDE bridge: the Unix socket `wisp run` connects to, plus the lockfile that lets a `wisp run`
-- in any terminal (tmux pane, :terminal) find this Neovim automatically.
local M = {}

local uv = vim.uv
local cfg = require("wisp.config")

local state = {
  server = nil,
  socket_path = nil,
  lockfile = nil,
  last_buf = nil,
  last_win = nil,
}

-- ---------------------------------------------------------------------------
-- Paths

local function default_socket_path()
  local base = vim.env.XDG_RUNTIME_DIR
  if not base or vim.fn.isdirectory(base) == 0 then
    base = vim.env.TMPDIR or "/tmp"
  end
  return vim.fs.joinpath(base, string.format("wisp-nvim-%d.sock", vim.fn.getpid()))
end

--- Directory shared with wisp core (`config::paths::ide_lockfile_dir`).
function M.lockfile_dir()
  local base = vim.env.XDG_RUNTIME_DIR
  if base and base ~= "" then
    return vim.fs.joinpath(base, "wisp", "ide")
  end
  local user = (vim.env.USER or vim.env.LOGNAME or "user"):gsub("[^%w%-_]", "_")
  return vim.fs.joinpath(vim.env.TMPDIR or "/tmp", "wisp-ide-" .. user)
end

-- ---------------------------------------------------------------------------
-- Editor context

local function is_code_buf(buf)
  return buf
    and vim.api.nvim_buf_is_valid(buf)
    and vim.bo[buf].buftype == ""
    and not vim.api.nvim_buf_get_name(buf):match("^wisp://")
end

--- The code buffer/window the user last worked in (skips the wisp terminal and diff scratch).
function M.code_target()
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  if is_code_buf(buf) then
    return buf, win
  end
  if is_code_buf(state.last_buf) then
    local w = state.last_win
    if not (w and vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == state.last_buf) then
      w = vim.fn.bufwinid(state.last_buf)
    end
    return state.last_buf, (w and w > 0) and w or win
  end
  return buf, win
end

local function severity_name(sev)
  if sev == vim.diagnostic.severity.WARN then
    return "warn"
  elseif sev == vim.diagnostic.severity.INFO then
    return "info"
  elseif sev == vim.diagnostic.severity.HINT then
    return "hint"
  end
  return "error"
end

local function collect_diagnostics(bufnr, max_items)
  local out = {}
  for _, d in ipairs(vim.diagnostic.get(bufnr)) do
    local name = (d.bufnr and vim.api.nvim_buf_is_valid(d.bufnr)) and vim.api.nvim_buf_get_name(d.bufnr) or ""
    out[#out + 1] = {
      file = name ~= "" and vim.fn.fnamemodify(name, ":.") or "<unnamed>",
      line = (d.lnum or 0) + 1,
      col = (d.col or 0) + 1,
      severity = severity_name(d.severity),
      message = (d.message or ""):gsub("\n", " "),
      source = d.source,
    }
    if #out >= (max_items or 20) then
      break
    end
  end
  return out
end

local function capture_visual_selection(bufnr)
  if bufnr ~= vim.api.nvim_get_current_buf() then
    return vim.NIL, vim.NIL
  end
  local mode = vim.fn.mode()
  if mode ~= "v" and mode ~= "V" and mode ~= "\22" then
    return vim.NIL, vim.NIL
  end
  local p1, p2 = vim.fn.getpos("v"), vim.fn.getpos(".")
  local region = vim.fn.getregionpos(p1, p2, { type = mode })
  if #region == 0 then
    return vim.NIL, vim.NIL
  end
  local first, last = region[1][1], region[#region][2]
  return {
    start_line = first[2],
    start_col = first[3],
    end_line = last[2],
    end_col = last[3],
  }, table.concat(vim.fn.getregion(p1, p2, { type = mode }), "\n")
end

function M.fetch_snapshot()
  local bufnr, win = M.code_target()
  local file = vim.api.nvim_buf_get_name(bufnr)
  local cursor = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win) or { 1, 0 }
  local ft = vim.bo[bufnr].filetype
  local selection, selected_text = capture_visual_selection(bufnr)
  return {
    ide_name = "nvim",
    cwd = vim.fn.getcwd(),
    active_file = file ~= "" and file or vim.NIL,
    language_id = (ft and ft ~= "") and ft or vim.NIL,
    cursor_line = cursor[1],
    cursor_col = cursor[2] + 1,
    selection = selection,
    selected_text = selected_text,
    diagnostics = collect_diagnostics(bufnr, 20),
  }
end

-- ---------------------------------------------------------------------------
-- Files & hunks

local function normalize_path(path)
  local abs = vim.fn.fnamemodify(path, ":p")
  return uv.fs_realpath(abs) or abs
end

--- Loaded buffer for `path`, if any.
function M.loaded_buf(path)
  local target = normalize_path(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(b)
    if vim.api.nvim_buf_is_loaded(b) and name ~= "" and normalize_path(name) == target then
      return b
    end
  end
end

local function find_buf_for_path(path)
  if not path or path == "" then
    return (M.code_target())
  end
  local b = M.loaded_buf(path)
  if b then
    return b
  end
  b = vim.fn.bufadd(vim.fn.fnamemodify(path, ":p"))
  vim.fn.bufload(b)
  return b
end

--- Current lines of `path` (open buffer first, then disk; `{}` for new files).
function M.read_lines(path)
  local b = M.loaded_buf(path)
  if b then
    return vim.api.nvim_buf_get_lines(b, 0, -1, false)
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  return vim.fn.filereadable(abs) == 1 and vim.fn.readfile(abs) or {}
end

--- Apply wisp hunks to a line list (bottom-up so line numbers stay valid). Pure.
function M.apply_hunks(lines, hunks)
  local out = vim.deepcopy(lines)
  local sorted = vim.deepcopy(hunks)
  table.sort(sorted, function(a, b)
    return (a.start_line or 1) > (b.start_line or 1)
  end)
  for _, h in ipairs(sorted) do
    local start0 = math.min(math.max(0, (h.start_line or 1) - 1), #out)
    for _ = 1, math.min(#(h.old_lines or {}), #out - start0) do
      table.remove(out, start0 + 1)
    end
    for i, nl in ipairs(h.new_lines or {}) do
      table.insert(out, start0 + i, nl)
    end
  end
  return out
end

--- Write `lines` to `path`: through the open buffer (and :write) or straight to disk.
function M.write_lines(path, lines)
  local abs = vim.fn.fnamemodify(path, ":p")
  vim.fn.mkdir(vim.fn.fnamemodify(abs, ":h"), "p")
  local b = M.loaded_buf(abs)
  if b then
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.api.nvim_buf_call(b, function()
      vim.cmd("silent! noautocmd write")
    end)
    return true
  end
  return vim.fn.writefile(lines, abs) == 0
end

-- ---------------------------------------------------------------------------
-- LSP queries (answered with Neovim's attached clients)

local function format_locations(res, max_items)
  local items = vim.islist(res) and res or ((type(res) == "table" and (res.uri or res.targetUri)) and { res } or {})
  local lines = {}
  for _, loc in ipairs(items) do
    local uri = loc.uri or loc.targetUri
    local range = loc.range or loc.targetSelectionRange or loc.targetRange
    if uri and range and range.start then
      lines[#lines + 1] = string.format(
        "%s:%d:%d",
        vim.fn.fnamemodify(vim.uri_to_fname(uri), ":."),
        (range.start.line or 0) + 1,
        (range.start.character or 0) + 1
      )
    end
    if #lines >= (max_items or 20) then
      break
    end
  end
  return #lines > 0 and table.concat(lines, "\n") or "[no locations]"
end

local function flatten_symbols(syms, depth, max_items, out)
  if type(syms) ~= "table" then
    return
  end
  for _, sym in ipairs(syms) do
    if #out >= max_items then
      return
    end
    local r = sym.range or (sym.location and sym.location.range)
    local line = r and r.start and ((r.start.line or 0) + 1) or 1
    local kind = sym.kind and vim.lsp.protocol.SymbolKind[sym.kind] or nil
    local name = string.rep("  ", depth) .. (sym.name or "?")
    out[#out + 1] = kind and string.format("%d: %s (%s)", line, name, kind) or string.format("%d: %s", line, name)
    if type(sym.children) == "table" then
      flatten_symbols(sym.children, depth + 1, max_items, out)
    end
  end
end

local function lsp_character(bufnr, line0, col1, encoding)
  local byte_col = math.max(0, (col1 or 1) - 1)
  local text = vim.api.nvim_buf_is_loaded(bufnr) and vim.api.nvim_buf_get_lines(bufnr, line0, line0 + 1, false)[1]
  if not text then
    return byte_col
  end
  if (encoding or "utf-16") == "utf-8" then
    return math.min(byte_col, #text)
  end
  local ok, idx = pcall(vim.str_utfindex, text, encoding or "utf-16", math.min(byte_col, #text), false)
  return ok and idx or byte_col
end

local LSP_METHODS = {
  definition = "textDocument/definition",
  references = "textDocument/references",
  hover = "textDocument/hover",
  symbols = "textDocument/documentSymbol",
}

function M.lsp_query(params)
  local action = params.action or "diagnostics"
  local max_items = params.max_results or 20
  if action == "diagnostics" then
    local diags = collect_diagnostics(params.path and find_buf_for_path(params.path) or nil, max_items)
    if #diags == 0 then
      return { output = "[no diagnostics]" }
    end
    local lines = {}
    for _, d in ipairs(diags) do
      lines[#lines + 1] = string.format("%s:%d:%d: %s: %s", d.file, d.line, d.col, d.severity, d.message)
    end
    return { output = table.concat(lines, "\n") }
  end

  local method = LSP_METHODS[action]
  if not method then
    return { output = "unsupported lsp_query action: " .. tostring(action) }
  end
  local bufnr = find_buf_for_path(params.path)
  if #vim.lsp.get_clients({ bufnr = bufnr }) == 0 then
    return { output = "lsp unavailable: no LSP client attached in Neovim" }
  end
  if #vim.lsp.get_clients({ bufnr = bufnr, method = method }) == 0 then
    return { output = "lsp unavailable: attached client(s) do not support " .. method }
  end

  local uri = vim.uri_from_bufnr(bufnr)
  local line0 = math.max(0, (params.line or 1) - 1)
  local resp = vim.lsp.buf_request_sync(bufnr, method, function(client)
    local pos = { line = line0, character = lsp_character(bufnr, line0, params.col, client.offset_encoding) }
    if action == "references" then
      return { textDocument = { uri = uri }, position = pos, context = { includeDeclaration = true } }
    elseif action == "symbols" then
      return { textDocument = { uri = uri } }
    end
    return { textDocument = { uri = uri }, position = pos }
  end, cfg.options.lsp_timeout_ms or 3000)
  if not resp then
    return { output = "[lsp timeout]" }
  end
  for _, item in pairs(resp) do
    local res = item.result
    if res ~= nil and res ~= vim.NIL then
      if action == "definition" or action == "references" then
        return { output = format_locations(res, max_items) }
      elseif action == "hover" and type(res) == "table" and res.contents ~= nil and res.contents ~= vim.NIL then
        local text = vim.trim(table.concat(vim.lsp.util.convert_input_to_markdown_lines(res.contents), "\n"))
        if text ~= "" then
          return { output = text }
        end
      elseif action == "symbols" then
        local lines = {}
        flatten_symbols(res, 0, max_items, lines)
        return { output = #lines > 0 and table.concat(lines, "\n") or "[no symbols]" }
      end
    end
  end
  return { output = "[no lsp results]" }
end

-- ---------------------------------------------------------------------------
-- RPC

local function handle_rpc(method, params, reply)
  if method == "handshake" then
    reply(true, {
      ide_name = "nvim",
      capabilities = {
        diff_review = true,
        approval_prompt = true,
        diagnostics = true,
        buffer_reload = true,
        events = true,
      },
    })
  elseif method == "fetch_snapshot" then
    reply(true, M.fetch_snapshot())
  elseif method == "lsp_query" then
    reply(true, M.lsp_query(params))
  elseif method == "propose_diff" then
    require("wisp.diff").review(params.file or "", params.hunks or {}, params.auto_approve == true, function(applied, edited)
      reply(true, { applied = applied == true, edited = edited == true })
    end)
  elseif method == "request_approval" then
    require("wisp.diff").approve(params.kind, params.summary, params.detail, function(approved)
      reply(true, { approved = approved == true })
    end)
  elseif method == "reload_buffers" then
    for _, f in ipairs(params.files or {}) do
      local b = M.loaded_buf(f)
      if b then
        vim.cmd("silent! checktime " .. b)
      end
    end
    if #(params.files or {}) == 0 then
      vim.cmd("silent! checktime")
    end
    reply(true, { ok = true })
  elseif method == "event" then
    require("wisp.status").handle(params)
    reply(true, vim.empty_dict())
  else
    reply(false, "unknown IDE RPC method: " .. tostring(method))
  end
end

local MAX_LINE = 1024 * 1024

local function serve_client(client)
  local buf = ""
  client:read_start(function(err, chunk)
    if err or not chunk then
      if not client:is_closing() then
        client:close()
      end
      return
    end
    buf = buf .. chunk
    if #buf > MAX_LINE and not buf:find("\n", 1, true) then
      buf = ""
      return
    end
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = buf:sub(1, nl - 1)
      buf = buf:sub(nl + 1)
      if line ~= "" then
        vim.schedule(function()
          local ok, req = pcall(vim.json.decode, line)
          local function write(resp)
            if not client:is_closing() then
              client:write(vim.json.encode(resp) .. "\n")
            end
          end
          if not ok or type(req) ~= "table" then
            write({ id = 0, ok = false, error = "invalid JSON request" })
            return
          end
          local replied = false
          local function reply(success, val)
            if replied then
              return
            end
            replied = true
            if success then
              write({ id = req.id, ok = true, result = val })
            else
              write({ id = req.id, ok = false, error = tostring(val) })
            end
          end
          local run_ok, run_err = pcall(handle_rpc, req.method, req.params or {}, reply)
          if not run_ok then
            reply(false, run_err)
          end
        end)
      end
    end
  end)
end

-- ---------------------------------------------------------------------------
-- Lockfile

function M.lockfile_path()
  return vim.fs.joinpath(M.lockfile_dir(), string.format("%d.json", vim.fn.getpid()))
end

function M.write_lockfile()
  if not state.socket_path then
    return
  end
  local dir = M.lockfile_dir()
  vim.fn.mkdir(dir, "p", tonumber("700", 8))
  local path = M.lockfile_path()
  local body = vim.json.encode({
    socket = state.socket_path,
    cwd = vim.fn.getcwd(-1, -1),
    pid = vim.fn.getpid(),
    ide_name = "nvim",
  })
  if vim.fn.writefile({ body }, path) == 0 then
    state.lockfile = path
  end
end

function M.remove_lockfile()
  if state.lockfile then
    pcall(uv.fs_unlink, state.lockfile)
    state.lockfile = nil
  end
end

-- ---------------------------------------------------------------------------
-- Lifecycle

function M.socket_path()
  return state.socket_path
end

--- Start the socket server (idempotent) and announce it; returns the socket path.
function M.start()
  if state.server and state.socket_path then
    return state.socket_path
  end
  local path = cfg.options.socket_path or default_socket_path()
  pcall(uv.fs_unlink, path)
  local server = uv.new_pipe(false)
  local ok, err = server:bind(path)
  if not ok then
    error("wisp.nvim failed binding socket " .. path .. ": " .. tostring(err))
  end
  pcall(uv.fs_chmod, path, tonumber("600", 8))
  server:listen(16, function(listen_err)
    if listen_err then
      return
    end
    local client = uv.new_pipe(false)
    if server:accept(client) then
      serve_client(client)
    else
      pcall(client.close, client)
    end
  end)
  state.server, state.socket_path = server, path
  vim.env.WISP_IDE_SOCKET = path -- inherited by :terminal children

  local group = vim.api.nvim_create_augroup("WispBridge", { clear = true })
  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    group = group,
    callback = function(ev)
      if is_code_buf(ev.buf) then
        state.last_buf, state.last_win = ev.buf, vim.api.nvim_get_current_win()
      end
    end,
  })
  vim.api.nvim_create_autocmd("DirChanged", { group = group, callback = M.write_lockfile })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = M.stop })
  M.write_lockfile()
  return path
end

function M.stop()
  M.remove_lockfile()
  if state.server then
    pcall(function()
      state.server:close()
    end)
    state.server = nil
  end
  if state.socket_path then
    pcall(uv.fs_unlink, state.socket_path)
    if vim.env.WISP_IDE_SOCKET == state.socket_path then
      vim.env.WISP_IDE_SOCKET = nil
    end
    state.socket_path = nil
  end
end

return M
