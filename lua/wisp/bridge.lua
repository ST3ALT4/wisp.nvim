--- The IDE socket wisp connects to (`--ide-socket`): editor snapshot, LSP queries, diff review,
--- and approvals over NDJSON.
local M = {}

local uv = vim.uv
local config = require("wisp.config")

local state = {
  server = nil,
  socket_path = nil,
}

--- The code window and buffer wisp should look at (not the wisp panel).
local function active_code_target()
  return require("wisp.panel").code_target()
end

local function default_socket_path()
  local base = vim.env.XDG_RUNTIME_DIR or vim.fn.stdpath("run") or "/tmp"
  if vim.fn.isdirectory(base) == 0 then
    base = "/tmp"
  end
  return vim.fs.joinpath(base, string.format("wisp-nvim-%d.sock", vim.fn.getpid()))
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
  local list = vim.diagnostic.get(bufnr)
  local out = {}
  local cap = max_items or 20
  for _, d in ipairs(list) do
    local name = (d.bufnr and vim.api.nvim_buf_is_valid(d.bufnr))
        and vim.api.nvim_buf_get_name(d.bufnr)
      or ""
    out[#out + 1] = {
      file = name ~= "" and vim.fn.fnamemodify(name, ":.") or "<unnamed>",
      line = (d.lnum or 0) + 1,
      col = (d.col or 0) + 1,
      severity = severity_name(d.severity),
      message = (d.message or ""):gsub("\n", " "),
      source = d.source,
    }
    if #out >= cap then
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
  local pos_start = vim.fn.getpos("v")
  local pos_end = vim.fn.getpos(".")
  local region_pos = vim.fn.getregionpos(pos_start, pos_end, { type = mode })
  if #region_pos == 0 then
    return vim.NIL, vim.NIL
  end
  local first = region_pos[1][1]
  local last = region_pos[#region_pos][2]
  local lines = vim.fn.getregion(pos_start, pos_end, { type = mode })
  return {
    start_line = first[2],
    start_col = first[3],
    end_line = last[2],
    end_col = last[3],
  }, table.concat(lines, "\n")
end

local function fetch_snapshot()
  local bufnr, win = active_code_target()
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

local function normalize_path(path)
  local abs = vim.fn.fnamemodify(path, ":p")
  return uv.fs_realpath(abs) or abs
end

local function find_buf_for_path(path)
  if not path or path == "" then
    local bufnr = active_code_target()
    return bufnr
  end
  local target = normalize_path(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local bname = vim.api.nvim_buf_get_name(b)
    if bname ~= "" and normalize_path(bname) == target then
      return b
    end
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  local bufnr = vim.fn.bufadd(abs)
  vim.fn.bufload(bufnr)
  return bufnr
end

local function format_lsp_locations(res, max_items)
  local items = {}
  if vim.islist(res) then
    items = res
  elseif type(res) == "table" and (res.uri or res.targetUri) then
    items = { res }
  end
  local lines = {}
  for _, loc in ipairs(items) do
    local uri = loc.uri or loc.targetUri
    local range = loc.range or loc.targetSelectionRange or loc.targetRange
    if uri and range and range.start then
      local fname = vim.uri_to_fname(uri)
      lines[#lines + 1] = string.format(
        "%s:%d:%d",
        vim.fn.fnamemodify(fname, ":."),
        (range.start.line or 0) + 1,
        (range.start.character or 0) + 1
      )
    end
    if #lines >= (max_items or 20) then
      break
    end
  end
  if #lines == 0 then
    return "[no locations]"
  end
  return table.concat(lines, "\n")
end

local function collect_symbols_flat(syms, depth, max_items, out)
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
    local indent = string.rep("  ", depth)
    out[#out + 1] = kind
        and string.format("%d: %s%s (%s)", line, indent, sym.name or "?", kind)
      or string.format("%d: %s%s", line, indent, sym.name or "?")
    if type(sym.children) == "table" and #sym.children > 0 then
      collect_symbols_flat(sym.children, depth + 1, max_items, out)
    end
  end
end

local function encode_lsp_character(bufnr, line0, col1, encoding)
  local byte_col = math.max(0, (col1 or 1) - 1)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return byte_col
  end
  local line_text = vim.api.nvim_buf_get_lines(bufnr, line0, line0 + 1, false)[1]
  if not line_text then
    return byte_col
  end
  local enc = encoding or "utf-16"
  if enc == "utf-8" then
    return math.min(byte_col, #line_text)
  end
  local ok, idx = pcall(vim.str_utfindex, line_text, enc, math.min(byte_col, #line_text), false)
  return ok and idx or byte_col
end

local function lsp_query(params)
  local action = params.action or "diagnostics"
  local max_items = params.max_results or 20
  if action == "diagnostics" then
    local bufnr = params.path and find_buf_for_path(params.path) or nil
    local diags = collect_diagnostics(bufnr, max_items)
    if #diags == 0 then
      return { output = "[no diagnostics]" }
    end
    local lines = {}
    for _, d in ipairs(diags) do
      lines[#lines + 1] = string.format("%s:%d:%d: %s: %s", d.file, d.line, d.col, d.severity, d.message)
    end
    return { output = table.concat(lines, "\n") }
  end

  local bufnr = find_buf_for_path(params.path)
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if #clients == 0 then
    return { output = "lsp unavailable: no LSP client attached in Neovim" }
  end

  local lsp_method
  if action == "definition" then
    lsp_method = "textDocument/definition"
  elseif action == "references" then
    lsp_method = "textDocument/references"
  elseif action == "hover" then
    lsp_method = "textDocument/hover"
  elseif action == "symbols" then
    lsp_method = "textDocument/documentSymbol"
  else
    return { output = "unsupported lsp_query action: " .. tostring(action) }
  end

  local capable = vim.lsp.get_clients({ bufnr = bufnr, method = lsp_method })
  if #capable == 0 then
    return { output = "lsp unavailable: attached client(s) do not support " .. lsp_method }
  end

  local uri = vim.uri_from_bufnr(bufnr)
  local line0 = math.max(0, (params.line or 1) - 1)
  local function build_params(client)
    local pos = {
      line = line0,
      character = encode_lsp_character(bufnr, line0, params.col, client.offset_encoding),
    }
    if action == "references" then
      return { textDocument = { uri = uri }, position = pos, context = { includeDeclaration = true } }
    elseif action == "symbols" then
      return { textDocument = { uri = uri } }
    end
    return { textDocument = { uri = uri }, position = pos }
  end

  local resp = vim.lsp.buf_request_sync(bufnr, lsp_method, build_params, config.options.lsp_timeout_ms or 3000)
  if not resp then
    return { output = "[lsp timeout]" }
  end

  for _, item in pairs(resp) do
    local res = item.result
    if res ~= nil and res ~= vim.NIL then
      if action == "definition" or action == "references" then
        return { output = format_lsp_locations(res, max_items) }
      elseif action == "hover" then
        if type(res) == "table" and res.contents ~= nil and res.contents ~= vim.NIL then
          local md = vim.lsp.util.convert_input_to_markdown_lines(res.contents)
          local text = vim.trim(table.concat(md, "\n"))
          if text ~= "" then
            return { output = text }
          end
        end
      elseif action == "symbols" then
        local lines = {}
        collect_symbols_flat(res, 0, max_items, lines)
        return { output = #lines > 0 and table.concat(lines, "\n") or "[no symbols]" }
      end
    end
  end
  return { output = "[no lsp results]" }
end

local function handle_rpc(method, params, reply)
  local review = require("wisp.review")
  if method == "handshake" then
    reply(true, {
      ide_name = "nvim",
      capabilities = {
        diff_review = true,
        approval_prompt = true,
        diagnostics = true,
        buffer_reload = true,
      },
    })
  elseif method == "fetch_snapshot" then
    reply(true, fetch_snapshot())
  elseif method == "lsp_query" then
    reply(true, lsp_query(params or {}))
  elseif method == "propose_diff" then
    review.propose(params.file or "", params.hunks or {}, params.auto_approve == true, function(applied, edited)
      reply(true, { applied = applied == true, edited = edited == true })
    end)
  elseif method == "request_approval" then
    review.approve(params.kind, params.summary, params.detail, function(approved)
      reply(true, { approved = approved == true })
    end)
  elseif method == "reload_buffers" then
    vim.cmd("silent! checktime")
    reply(true, { ok = true })
  else
    reply(false, "unknown IDE RPC method: " .. tostring(method))
  end
end

function M.ensure_server()
  config.apply()
  if state.server and state.socket_path then
    return state.socket_path
  end

  local sock_path = config.options.socket_path or default_socket_path()
  pcall(uv.fs_unlink, sock_path)

  local server = uv.new_pipe(false)
  local ok, err = server:bind(sock_path)
  if not ok then
    error("wisp.nvim failed binding socket " .. sock_path .. ": " .. tostring(err))
  end

  server:listen(16, function(listen_err)
    if listen_err then
      return
    end
    local client = uv.new_pipe(false)
    local accept_ok = server:accept(client)
    if not accept_ok then
      pcall(client.close, client)
      return
    end
    local buf = ""
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        if not client:is_closing() then
          client:close()
        end
        return
      end
      buf = buf .. chunk
      while true do
        local nl = buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = buf:sub(1, nl - 1)
        buf = buf:sub(nl + 1)
        if line ~= "" then
          vim.schedule(function()
            local dec_ok, req = pcall(vim.json.decode, line)
            local function write_resp(resp)
              if not client:is_closing() then
                client:write(vim.json.encode(resp) .. "\n")
              end
            end
            if not dec_ok or type(req) ~= "table" then
              write_resp({ id = 0, ok = false, error = "invalid JSON request" })
              return
            end
            local replied = false
            local function reply(ok_flag, val_or_err)
              if replied then
                return
              end
              replied = true
              if ok_flag then
                write_resp({ id = req.id, ok = true, result = val_or_err })
              else
                write_resp({ id = req.id, ok = false, error = tostring(val_or_err) })
              end
            end
            local run_ok, run_err = pcall(handle_rpc, req.method, req.params or {}, reply)
            if not run_ok and not replied then
              reply(false, run_err)
            end
          end)
        end
      end
    end)
  end)

  state.server = server
  state.socket_path = sock_path
  return sock_path
end

function M.stop_server()
  if state.server then
    pcall(function()
      state.server:close()
    end)
    state.server = nil
  end
  if state.socket_path then
    pcall(uv.fs_unlink, state.socket_path)
    state.socket_path = nil
  end
end

--- The socket path, if the server is running.
---@return string|nil
function M.socket_path()
  return state.socket_path
end

M.collect_diagnostics = collect_diagnostics
M.normalize_path = normalize_path

return M
