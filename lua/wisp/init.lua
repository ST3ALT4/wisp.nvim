local M = {}

local uv = vim.uv
local ui = require("wisp.ui")

M.config = {
  wisp_bin = "wisp",
  socket_path = nil,
  auto_approve = false,
  auto_start_server = true,
  lsp_timeout_ms = 3000,
  on_diff_proposal = nil,
  on_approval = nil,
  ui = {
    width = nil,
    prompt_height = 4,
    show_thinking = true,
    collapse_thinking = false,
    default_mode = "run",
  },
}

local state = {
  server = nil,
  socket_path = nil,
  active_job = nil,
  initialized_global = false,
  cleanup_registered = false,
}

local function apply_global_config()
  if state.initialized_global then
    return
  end
  state.initialized_global = true
  local g_opts = vim.g.wisp
  if type(g_opts) == "function" then
    g_opts = g_opts()
  end
  if type(g_opts) == "table" then
    M.config = vim.tbl_deep_extend("force", M.config, g_opts)
  end
  ui.configure(M.config.ui)
end

local function ensure_cleanup_autocmd()
  if state.cleanup_registered then
    return
  end
  state.cleanup_registered = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("WispNvimCleanup", { clear = true }),
    callback = function()
      M.stop()
      M.stop_server()
    end,
  })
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

local function active_code_target()
  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name:match("^wisp://") or vim.bo[bufnr].buftype == "nofile" then
    local ctx = ui.get_source_context()
    if ctx.bufnr and vim.api.nvim_buf_is_valid(ctx.bufnr) then
      bufnr = ctx.bufnr
    end
    if ctx.win and vim.api.nvim_win_is_valid(ctx.win) then
      win = ctx.win
    end
  end
  return bufnr, win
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

  local resp = vim.lsp.buf_request_sync(bufnr, lsp_method, build_params, M.config.lsp_timeout_ms or 3000)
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

function M.on_diff_proposal(file, hunks, auto_approve, on_done)
  if type(M.config.on_diff_proposal) == "function" then
    local applied = M.config.on_diff_proposal(file, hunks, auto_approve) == true
    if on_done then
      on_done(applied)
    end
    return applied
  end
  if auto_approve or M.config.auto_approve then
    local applied = apply_hunks_on_disk_or_buf(file, hunks)
    if on_done then
      on_done(applied)
    end
    return applied
  end
  if #vim.api.nvim_list_uis() == 0 then
    if on_done then
      on_done(false)
    end
    return false
  end
  if on_done then
    ui.show_diff_modal(file, hunks, function(accepted)
      local applied = accepted and apply_hunks_on_disk_or_buf(file, hunks) or false
      on_done(applied)
    end)
    return nil
  end
  local choice = vim.fn.confirm(
    string.format("Apply %d wisp diff hunk(s) to %s?", #hunks, vim.fn.fnamemodify(file, ":.")),
    "&Yes\n&No",
    2
  )
  return choice == 1 and apply_hunks_on_disk_or_buf(file, hunks) or false
end

function M.on_approval(kind, summary, detail, on_done)
  if type(M.config.on_approval) == "function" then
    local approved = M.config.on_approval(kind, summary, detail) == true
    if on_done then
      on_done(approved)
    end
    return approved
  end
  if M.config.auto_approve then
    if on_done then
      on_done(true)
    end
    return true
  end
  if #vim.api.nvim_list_uis() == 0 then
    if on_done then
      on_done(false)
    end
    return false
  end
  if on_done then
    ui.show_approval_modal(kind, summary, detail, on_done)
    return nil
  end
  local msg = string.format("[%s] %s\n%s", kind or "action", summary or "", detail or "")
  return vim.fn.confirm(msg, "&Approve\n&Deny", 2) == 1
end

local function handle_rpc(method, params, reply)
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
    M.on_diff_proposal(
      params.file or "",
      params.hunks or {},
      params.auto_approve == true,
      function(applied)
        reply(true, { applied = applied == true })
      end
    )
  elseif method == "request_approval" then
    M.on_approval(params.kind, params.summary, params.detail, function(approved)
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
  apply_global_config()
  ensure_cleanup_autocmd()
  if state.server and state.socket_path then
    return state.socket_path
  end

  local sock_path = M.config.socket_path or default_socket_path()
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

local function make_line_pump(on_line)
  local pending = ""
  return function(err, data)
    if err then
      vim.schedule(function()
        ui.append_raw_line("[stream error] " .. tostring(err), "WispToolErr")
      end)
      return
    end
    if not data then
      if pending ~= "" then
        local tail = pending
        pending = ""
        vim.schedule(function()
          on_line(tail)
        end)
      end
      return
    end
    pending = pending .. data
    local ready = {}
    while true do
      local nl = pending:find("\n", 1, true)
      if not nl then
        break
      end
      local line = pending:sub(1, nl - 1):gsub("\r$", "")
      pending = pending:sub(nl + 1)
      ready[#ready + 1] = line
    end
    if #ready > 0 then
      vim.schedule(function()
        for _, line in ipairs(ready) do
          on_line(line)
        end
      end)
    end
  end
end

local function handle_stdout_line(line)
  if line == "" then
    if ui.is_raw_stream() then
      ui.append_raw_line("", nil)
    end
    return
  end
  local ok, ev = pcall(vim.json.decode, line)
  if ok and type(ev) == "table" and (ev.type or ev.kind) then
    ui.handle_event(ev)
  else
    ui.append_raw_line(line, nil)
  end
end

local function handle_stderr_line(line)
  if line == "" then
    return
  end
  ui.append_raw_line("  [stderr] " .. line, "WispMuted")
end

local function spawn_wisp(args)
  apply_global_config()
  ensure_cleanup_autocmd()
  M.stop()

  if vim.fn.executable(M.config.wisp_bin) == 0 then
    local msg = string.format("wisp binary not found: %s", tostring(M.config.wisp_bin))
    ui.append_raw_line("  ✗ " .. msg, "WispToolErr")
    ui.finish_command(1)
    vim.notify("wisp.nvim: " .. msg, vim.log.levels.ERROR)
    return
  end

  local job
  job = vim.system(args, {
    text = true,
    stdout = make_line_pump(handle_stdout_line),
    stderr = make_line_pump(handle_stderr_line),
  }, function(res)
    vim.schedule(function()
      if state.active_job == job then
        state.active_job = nil
      end
      ui.finish_command(res.code)
    end)
  end)
  state.active_job = job
end

local function resolve_selection_suffix(opts)
  if not opts or not opts.range then
    return ""
  end
  local target_buf = nil
  local l1, l2
  if type(opts.range) == "table" then
    target_buf = opts.range.bufnr
    l1 = opts.range.line1
    l2 = opts.range.line2
  elseif opts.range > 0 then
    target_buf = opts.bufnr or active_code_target()
    l1 = opts.line1
    l2 = opts.line2
  end
  if not target_buf or not vim.api.nvim_buf_is_valid(target_buf) or not l1 or not l2 then
    return ""
  end
  local sel = vim.api.nvim_buf_get_lines(target_buf, l1 - 1, l2, false)
  local ft = vim.bo[target_buf].filetype or ""
  return string.format("\n\nSelection:\n```%s\n%s\n```", ft, table.concat(sel, "\n"))
end

local function format_ctx_label(opts)
  local bufnr = (opts and opts.bufnr and vim.api.nvim_buf_is_valid(opts.bufnr))
      and opts.bufnr
    or active_code_target()
  local name = vim.api.nvim_buf_get_name(bufnr)
  local rel = name ~= "" and vim.fn.fnamemodify(name, ":~:.") or "[No Name]"
  if opts and type(opts.range) == "table" then
    return string.format("%s:%d-%d", rel, opts.range.line1, opts.range.line2)
  elseif opts and type(opts.range) == "number" and opts.range > 0 and opts.line1 and opts.line2 then
    return string.format("%s:%d-%d", rel, opts.line1, opts.line2)
  end
  return rel
end

function M.run(prompt, opts)
  apply_global_config()
  local text = vim.trim(prompt or "")
  if text == "" then
    vim.ui.input({ prompt = "wisp run: " }, function(input)
      if input and vim.trim(input) ~= "" then
        M.run(input, opts)
      end
    end)
    return
  end

  local sock = M.ensure_server()
  local full_prompt = text .. resolve_selection_suffix(opts)
  local args = { M.config.wisp_bin, "--json", "run", "--ide-socket", sock, "--no-stdin" }
  if M.config.auto_approve then
    table.insert(args, "--auto-approve")
  end
  table.insert(args, "--")
  table.insert(args, full_prompt)

  ui.begin_turn("run", text, format_ctx_label(opts))
  spawn_wisp(args)
end

function M.ask(prompt, opts)
  apply_global_config()
  local text = vim.trim(prompt or "")
  if text == "" then
    vim.ui.input({ prompt = "wisp ask: " }, function(input)
      if input and vim.trim(input) ~= "" then
        M.ask(input, opts)
      end
    end)
    return
  end

  local full_prompt = text .. resolve_selection_suffix(opts)
  ui.begin_turn("ask", text, format_ctx_label(opts))
  spawn_wisp({ M.config.wisp_bin, "--json", "ask", "--no-stdin", "--", full_prompt })
end

function M.doctor()
  apply_global_config()
  ui.begin_command("wisp doctor")
  spawn_wisp({ M.config.wisp_bin, "--color", "never", "doctor" })
end

function M.stop()
  if state.active_job then
    pcall(function()
      state.active_job:kill("sigterm")
    end)
    state.active_job = nil
    ui.finish_command(143)
  end
end

function M.toggle(opts)
  apply_global_config()
  if ui.is_open() then
    ui.close()
  else
    ui.open({ focus_prompt = true, range_opts = opts })
  end
end

function M.open(opts)
  apply_global_config()
  ui.open(opts)
end

function M.close()
  ui.close()
end

function M.clear()
  ui.clear()
end

function M.status()
  return {
    socket_path = state.socket_path,
    running = state.active_job ~= nil,
    ui_open = ui.is_open(),
  }
end

ui.set_handlers({
  on_submit = function(text, mode, ctx)
    if mode == "ask" then
      M.ask(text, ctx)
    else
      M.run(text, ctx)
    end
  end,
  on_stop = function()
    M.stop()
  end,
})

function M.setup(opts)
  apply_global_config()
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  ui.configure(M.config.ui)
  ensure_cleanup_autocmd()
  if M.config.auto_start_server then
    M.ensure_server()
  end
end

return M
