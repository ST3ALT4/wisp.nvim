local M = {}

local uv = vim.uv or vim.loop

M.config = {
  wisp_bin = "wisp",
  socket_path = nil,
  auto_approve = false,
  auto_start_server = true,
  on_diff_proposal = nil,
  on_approval = nil,
}

local state = {
  server = nil,
  socket_path = nil,
  active_job = nil,
  out_buf = nil,
}

local function default_socket_path()
  local base = vim.env.XDG_RUNTIME_DIR or vim.fn.stdpath("run") or "/tmp"
  if vim.fn.isdirectory(base) == 0 then
    base = "/tmp"
  end
  return string.format("%s/wisp-nvim-%d.sock", base, vim.fn.getpid())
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
    local name = vim.api.nvim_buf_get_name(d.bufnr or 0)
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

local function fetch_snapshot()
  local bufnr = vim.api.nvim_get_current_buf()
  local file = vim.api.nvim_buf_get_name(bufnr)
  local cursor = vim.api.nvim_win_get_cursor(0)
  local ft = vim.bo[bufnr].filetype
  return {
    ide_name = "nvim",
    cwd = vim.fn.getcwd(),
    active_file = file ~= "" and file or vim.NIL,
    language_id = (ft and ft ~= "") and ft or vim.NIL,
    cursor_line = cursor[1],
    cursor_col = cursor[2] + 1,
    selection = vim.NIL,
    selected_text = vim.NIL,
    diagnostics = collect_diagnostics(bufnr, 20),
  }
end

local function find_buf_for_path(path)
  if not path or path == "" then
    return vim.api.nvim_get_current_buf()
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == abs then
      return b
    end
  end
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

  local pos = {
    line = math.max(0, (params.line or 1) - 1),
    character = math.max(0, (params.col or 1) - 1),
  }
  local uri = vim.uri_from_bufnr(bufnr)
  local lsp_method, req_params
  if action == "definition" then
    lsp_method = "textDocument/definition"
    req_params = { textDocument = { uri = uri }, position = pos }
  elseif action == "references" then
    lsp_method = "textDocument/references"
    req_params = { textDocument = { uri = uri }, position = pos, context = { includeDeclaration = true } }
  elseif action == "hover" then
    lsp_method = "textDocument/hover"
    req_params = { textDocument = { uri = uri }, position = pos }
  elseif action == "symbols" then
    lsp_method = "textDocument/documentSymbol"
    req_params = { textDocument = { uri = uri } }
  else
    return { output = "unsupported lsp_query action: " .. tostring(action) }
  end

  local resp = vim.lsp.buf_request_sync(bufnr, lsp_method, req_params, 3000)
  if not resp then
    return { output = "[lsp timeout]" }
  end
  for _, item in pairs(resp) do
    if item.result ~= nil then
      if action == "definition" or action == "references" then
        return { output = format_lsp_locations(item.result, max_items) }
      elseif action == "hover" then
        local c = item.result.contents
        if type(c) == "string" then
          return { output = c }
        elseif type(c) == "table" and type(c.value) == "string" then
          return { output = c.value }
        end
        return { output = vim.inspect(c) }
      elseif action == "symbols" then
        local lines = {}
        for _, sym in ipairs(item.result or {}) do
          local r = sym.range or (sym.location and sym.location.range)
          local line = r and r.start and ((r.start.line or 0) + 1) or 1
          lines[#lines + 1] = string.format("%d: %s", line, sym.name or "?")
          if #lines >= max_items then
            break
          end
        end
        return { output = #lines > 0 and table.concat(lines, "\n") or "[no symbols]" }
      end
    end
  end
  return { output = "[no lsp results]" }
end

local function apply_hunks_on_disk_or_buf(file, hunks)
  local abs = vim.fn.fnamemodify(file, ":p")
  local bufnr = nil
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == abs then
      bufnr = b
      break
    end
  end

  if #hunks == 1 and (#(hunks[1].old_lines or {}) == 0) and (hunks[1].start_line or 1) == 1 then
    local lines = hunks[1].new_lines or {}
    vim.fn.mkdir(vim.fn.fnamemodify(abs, ":h"), "p")
    vim.fn.writefile(lines, abs)
    if bufnr then
      vim.api.nvim_buf_call(bufnr, function()
        vim.cmd("silent! checktime")
      end)
    end
    return true
  end

  local lines = bufnr and vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    or (vim.fn.filereadable(abs) == 1 and vim.fn.readfile(abs) or {})
  -- Apply hunks from bottom to top so line numbers stay stable.
  local sorted = vim.deepcopy(hunks)
  table.sort(sorted, function(a, b)
    return (a.start_line or 1) > (b.start_line or 1)
  end)
  for _, h in ipairs(sorted) do
    local start0 = math.max(0, (h.start_line or 1) - 1)
    local old_len = #(h.old_lines or {})
    local new_lines = h.new_lines or {}
    for _ = 1, old_len do
      table.remove(lines, start0 + 1)
    end
    for idx, nl in ipairs(new_lines) do
      table.insert(lines, start0 + idx, nl)
    end
  end
  if bufnr then
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.api.nvim_buf_call(bufnr, function()
      vim.cmd("silent! write")
    end)
  else
    vim.fn.mkdir(vim.fn.fnamemodify(abs, ":h"), "p")
    vim.fn.writefile(lines, abs)
  end
  return true
end

function M.on_diff_proposal(file, hunks, auto_approve)
  if type(M.config.on_diff_proposal) == "function" then
    return M.config.on_diff_proposal(file, hunks, auto_approve)
  end
  if auto_approve then
    return apply_hunks_on_disk_or_buf(file, hunks)
  end
  if #vim.api.nvim_list_uis() == 0 then
    return false
  end
  local choice = vim.fn.confirm(
    string.format("Apply %d wisp diff hunk(s) to %s?", #hunks, vim.fn.fnamemodify(file, ":.")),
    "&Yes\n&No",
    2
  )
  if choice == 1 then
    return apply_hunks_on_disk_or_buf(file, hunks)
  end
  return false
end

function M.on_approval(kind, summary, detail)
  if type(M.config.on_approval) == "function" then
    return M.config.on_approval(kind, summary, detail)
  end
  if #vim.api.nvim_list_uis() == 0 then
    return false
  end
  local msg = string.format("[%s] %s\n%s", kind or "action", summary or "", detail or "")
  return vim.fn.confirm(msg, "&Approve\n&Deny", 2) == 1
end

local function handle_rpc(method, params)
  if method == "handshake" then
    return {
      ide_name = "nvim",
      capabilities = {
        diff_review = true,
        approval_prompt = true,
        diagnostics = true,
        buffer_reload = true,
      },
    }
  elseif method == "fetch_snapshot" then
    return fetch_snapshot()
  elseif method == "lsp_query" then
    return lsp_query(params or {})
  elseif method == "propose_diff" then
    local applied = M.on_diff_proposal(
      params.file or "",
      params.hunks or {},
      params.auto_approve == true
    )
    return { applied = applied == true }
  elseif method == "request_approval" then
    local approved = M.on_approval(params.kind, params.summary, params.detail)
    return { approved = approved == true }
  elseif method == "reload_buffers" then
    vim.cmd("silent! checktime")
    return { ok = true }
  end
  error("unknown IDE RPC method: " .. tostring(method))
end

function M.ensure_server()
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
    server:accept(client)
    local buf = ""
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        client:close()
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
            local resp
            if not dec_ok or type(req) ~= "table" then
              resp = { id = 0, ok = false, error = "invalid JSON request" }
            else
              local run_ok, res_or_err = pcall(handle_rpc, req.method, req.params)
              if run_ok then
                resp = { id = req.id, ok = true, result = res_or_err }
              else
                resp = { id = req.id, ok = false, error = tostring(res_or_err) }
              end
            end
            if not client:is_closing() then
              client:write(vim.json.encode(resp) .. "\n")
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

local function ensure_output_buffer()
  if state.out_buf and vim.api.nvim_buf_is_valid(state.out_buf) then
    return state.out_buf
  end
  vim.cmd("botright new")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_name(buf, "wisp://output")
  state.out_buf = buf
  return buf
end

local function append_lines(buf, lines)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local count = vim.api.nvim_buf_line_count(buf)
  vim.api.nvim_buf_set_lines(buf, count, count, false, lines)
end

local function spawn_wisp(args)
  M.stop()
  local buf = ensure_output_buffer()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "$ " .. table.concat(args, " "), "" })
  state.active_job = vim.fn.jobstart(args, {
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = function(_, data)
      if data then
        vim.schedule(function()
          for _, line in ipairs(data) do
            if line ~= "" then
              local ok, ev = pcall(vim.json.decode, line)
              if ok and type(ev) == "table" and ev.kind then
                if ev.kind == "token_delta" and ev.text then
                  local last = vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1] or ""
                  local parts = vim.split(last .. ev.text, "\n", { plain = true })
                  local count = vim.api.nvim_buf_line_count(buf)
                  vim.api.nvim_buf_set_lines(buf, count - 1, count, false, parts)
                elseif ev.kind == "completed" then
                  append_lines(buf, { "", "--- done ---" })
                elseif ev.kind == "failed" then
                  append_lines(buf, { "", "ERROR: " .. tostring(ev.message) })
                end
              else
                append_lines(buf, { line })
              end
            end
          end
        end)
      end
    end,
    on_stderr = function(_, data)
      if data then
        vim.schedule(function()
          for _, line in ipairs(data) do
            if line ~= "" then
              append_lines(buf, { "[stderr] " .. line })
            end
          end
        end)
      end
    end,
    on_exit = function()
      state.active_job = nil
    end,
  })
end

function M.run(prompt, opts)
  local sock = M.ensure_server()
  local text = vim.trim(prompt or "")
  if text == "" then
    text = vim.fn.input("wisp prompt: ")
  end
  if vim.trim(text) == "" then
    return
  end
  local args = { M.config.wisp_bin, "--json", "run", "--ide-socket", sock, "--no-stdin" }
  if M.config.auto_approve then
    table.insert(args, "--auto-approve")
  end
  if opts and opts.range and opts.range > 0 then
    local sel = vim.api.nvim_buf_get_lines(0, opts.line1 - 1, opts.line2, false)
    text = text .. "\n\nSelection:\n```" .. (vim.bo.filetype or "") .. "\n" .. table.concat(sel, "\n") .. "\n```"
  end
  table.insert(args, text)
  spawn_wisp(args)
end

function M.ask(prompt)
  local text = vim.trim(prompt or "")
  if text == "" then
    text = vim.fn.input("wisp ask: ")
  end
  if vim.trim(text) == "" then
    return
  end
  spawn_wisp({ M.config.wisp_bin, "--json", "ask", "--no-stdin", text })
end

function M.doctor()
  spawn_wisp({ M.config.wisp_bin, "doctor" })
end

function M.stop()
  if state.active_job then
    pcall(vim.fn.jobstop, state.active_job)
    state.active_job = nil
  end
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  if M.config.auto_start_server then
    M.ensure_server()
  end
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("WispNvimCleanup", { clear = true }),
    callback = function()
      M.stop()
      M.stop_server()
    end,
  })
end

return M
