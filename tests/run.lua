-- Headless test suite for wisp.nvim on Neovim >= 0.12.7.
-- Run with: nvim --clean --headless -l tests/run.lua

local uv = vim.uv
local root = uv.cwd()
vim.opt.runtimepath:prepend(root)

local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, "p")

vim.env.XDG_RUNTIME_DIR = tmp_dir
vim.env.TMUX = nil

local function cleanup()
  pcall(function()
    require("wisp").stop_server()
  end)
  vim.fn.delete(tmp_dir, "rf")
end

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", msg or "assert_eq", vim.inspect(expected), vim.inspect(actual)))
  end
end

local function assert_contains(haystack, needle, msg)
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error(string.format("%s: expected substring %q in %q", msg or "assert_contains", needle, tostring(haystack)))
  end
end

local function rpc_call(sock_path, id, method, params)
  local pipe = uv.new_pipe(false)
  local connected, conn_err
  pipe:connect(sock_path, function(err)
    conn_err = err
    connected = true
  end)
  assert(vim.wait(2000, function()
    return connected == true
  end, 10), "connect timeout: " .. tostring(conn_err))
  assert(not conn_err, "connect error: " .. tostring(conn_err))

  local buf = ""
  local resp
  pipe:read_start(function(err, chunk)
    if err or not chunk then
      return
    end
    buf = buf .. chunk
    local nl = buf:find("\n", 1, true)
    if nl then
      local line = buf:sub(1, nl - 1)
      local ok, decoded = pcall(vim.json.decode, line)
      if ok then
        resp = decoded
      end
    end
  end)

  pipe:write(vim.json.encode({ id = id, method = method, params = params or vim.empty_dict() }) .. "\n")
  assert(vim.wait(3000, function()
    return resp ~= nil
  end, 10), "RPC response timeout for " .. method)
  pipe:close()
  return resp
end


local function wait_for(fn, msg, ms)
  assert(vim.wait(ms or 3000, fn, 10), msg or "wait_for timeout")
end

local function run_tests()
  -- 1. Commands + help.
  vim.cmd("runtime plugin/wisp.lua")
  for _, cmd in ipairs({ "Wisp", "WispSend", "WispSessions", "WispComplete", "WispDoctor" }) do
    assert_eq(vim.fn.exists(":" .. cmd), 2, "command exists :" .. cmd)
  end
  for _, gone in ipairs({ "WispToggle", "WispRun", "WispAsk", "WispClear" }) do
    assert_eq(vim.fn.exists(":" .. gone), 0, "sidebar command removed :" .. gone)
  end
  vim.cmd("helptags " .. vim.fn.fnameescape(vim.fs.joinpath(root, "doc")))
  assert(#vim.api.nvim_get_runtime_file("doc/wisp.txt", false) == 1, "doc/wisp.txt reachable")

  -- 2. Bridge + lockfile discovery.
  local project = vim.fs.joinpath(tmp_dir, "proj")
  vim.fn.mkdir(project, "p")
  vim.cmd.cd(vim.fn.fnameescape(project))
  local sock_path = vim.fs.joinpath(tmp_dir, "test.sock")
  local wisp = require("wisp")
  wisp.setup({ wisp_bin = "wisp-does-not-exist", socket_path = sock_path })
  assert_eq(wisp.socket(), sock_path, "socket path")
  assert_eq(vim.env.WISP_IDE_SOCKET, sock_path, "WISP_IDE_SOCKET exported for :terminal")
  local bridge = require("wisp.bridge")
  local lock = bridge.lockfile_path()
  assert_eq(lock, vim.fs.joinpath(tmp_dir, "wisp", "ide", vim.fn.getpid() .. ".json"), "lockfile path")
  local lock_data = vim.json.decode(table.concat(vim.fn.readfile(lock), "\n"))
  assert_eq(lock_data.socket, sock_path, "lockfile socket")
  assert_eq(lock_data.cwd, vim.fn.getcwd(), "lockfile cwd")
  assert_eq(lock_data.pid, vim.fn.getpid(), "lockfile pid")
  local sub = vim.fs.joinpath(project, "sub")
  vim.fn.mkdir(sub, "p")
  vim.cmd.cd(vim.fn.fnameescape(sub))
  lock_data = vim.json.decode(table.concat(vim.fn.readfile(lock), "\n"))
  assert_eq(lock_data.cwd, sub, "lockfile follows :cd")
  vim.cmd.cd(vim.fn.fnameescape(project))

  -- 3. Handshake, snapshot.
  local sample_file = vim.fs.joinpath(project, "sample.lua")
  vim.fn.writefile({ "local a = 1", "local b = 2", "local c = 3" }, sample_file)
  vim.cmd.edit(vim.fn.fnameescape(sample_file))
  local sample_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_cursor(0, { 2, 2 })
  local diag_ns = vim.api.nvim_create_namespace("wisp_test_diag")
  vim.diagnostic.set(diag_ns, sample_buf, {
    { lnum = 1, col = 6, severity = vim.diagnostic.severity.WARN, message = "unused local", source = "test" },
  })
  local hs = rpc_call(sock_path, 1, "handshake")
  assert(hs.ok, "handshake ok")
  assert_eq(hs.result.capabilities.events, true, "events capability")
  local snap = rpc_call(sock_path, 2, "fetch_snapshot")
  assert_eq(snap.result.cursor_line, 2, "snapshot cursor_line")
  assert_eq(snap.result.diagnostics[1].message, "unused local", "snapshot diagnostic")

  -- 4. LSP queries through Neovim's clients.
  local lsp_client_id = vim.lsp.start({
    name = "wisp-mock-lsp",
    cmd = function(dispatchers)
      return {
        request = function(method, _params, callback)
          if method == "initialize" then
            callback(nil, {
              capabilities = {
                hoverProvider = true,
                documentSymbolProvider = true,
              },
            })
          elseif method == "textDocument/hover" then
            callback(nil, vim.NIL)
          elseif method == "textDocument/documentSymbol" then
            callback(nil, {
              {
                name = "Outer",
                kind = 5,
                range = { start = { line = 0, character = 0 }, ["end"] = { line = 2, character = 0 } },
                children = {
                  {
                    name = "inner",
                    kind = 12,
                    range = { start = { line = 1, character = 0 }, ["end"] = { line = 1, character = 5 } },
                  },
                },
              },
            })
          elseif method == "shutdown" then
            callback(nil, nil)
          end
          return true, 1
        end,
        notify = function(method)
          if method == "exit" then
            dispatchers.on_exit(0, 0)
          end
          return true
        end,
        is_closing = function()
          return false
        end,
        terminate = function() end,
      }
    end,
    root_dir = tmp_dir,
  }, { bufnr = sample_buf })
  assert(lsp_client_id ~= nil, "mock LSP attached")

  local hover_res = rpc_call(sock_path, 3, "lsp_query", { action = "hover", path = sample_file, line = 2, col = 3 })
  assert(hover_res.ok, "hover query ok with vim.NIL")
  assert_eq(hover_res.result.output, "[no lsp results]", "vim.NIL hover output")

  local sym_res = rpc_call(sock_path, 4, "lsp_query", { action = "symbols", path = sample_file })
  assert(sym_res.ok, "symbols query ok")
  assert_contains(sym_res.result.output, "1: Outer", "parent symbol present")
  assert_contains(sym_res.result.output, "2:   inner", "child symbol present")

  local t0 = uv.hrtime()
  local ref_res = rpc_call(sock_path, 5, "lsp_query", { action = "references", path = sample_file, line = 2, col = 3 })
  local elapsed_ms = (uv.hrtime() - t0) / 1e6
  assert(ref_res.ok, "unsupported method handled")
  assert_contains(ref_res.result.output, "do not support", "unsupported method message")
  assert(elapsed_ms < 1000, "unsupported method did not wait 3000ms")

  -- 5. Hunks: pure apply, auto-approve over RPC, headless review rejects.
  local applied = bridge.apply_hunks({ "a", "b", "c" }, {
    { start_line = 3, old_lines = { "c" }, new_lines = { "C", "D" } },
    { start_line = 1, old_lines = {}, new_lines = { "head" } },
  })
  assert_eq(table.concat(applied, ","), "head,a,b,C,D", "apply_hunks bottom-up")
  local patch = rpc_call(sock_path, 6, "propose_diff", {
    file = sample_file,
    auto_approve = true,
    hunks = { { file = sample_file, start_line = 1, old_lines = {}, new_lines = { "-- header" }, rationale = "" } },
  })
  assert(patch.ok and patch.result.applied == true, "auto-approved diff applied")
  assert_eq(#vim.fn.readfile(sample_file), 4, "line 1 insert keeps file")
  local headless = rpc_call(sock_path, 7, "propose_diff", {
    file = sample_file,
    hunks = { { file = sample_file, start_line = 1, old_lines = { "-- header" }, new_lines = {}, rationale = "" } },
  })
  assert(headless.ok and headless.result.applied == false, "no UI -> not applied")

  -- 6. Native diff tab: edit the proposal, :write accepts it (edited = true).
  local diff = require("wisp.diff")
  local real_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  local result
  diff.review(sample_file, {
    { file = sample_file, start_line = 2, old_lines = { "local a = 1" }, new_lines = { "local a = 10" }, rationale = "" },
  }, false, function(ok, edited)
    result = { ok = ok, edited = edited }
  end)
  assert_eq(vim.api.nvim_buf_get_name(0):match("wisp://proposed/.*sample%.lua") ~= nil, true, "proposal buffer open")
  assert_eq(vim.wo.diff, true, "proposal window in diff mode")
  vim.api.nvim_buf_set_lines(0, 2, 3, false, { "local b = 20" })
  vim.cmd("write")
  wait_for(function()
    return result ~= nil
  end, "diff accept callback")
  assert_eq(result.ok, true, "diff accepted")
  assert_eq(result.edited, true, "user edit detected")
  local after = vim.fn.readfile(sample_file)
  assert_eq(after[2], "local a = 10", "proposal applied")
  assert_eq(after[3], "local b = 20", "user's tweak applied")
  assert_eq(#vim.api.nvim_list_tabpages(), 1, "diff tab closed")

  local rejected
  diff.review(sample_file, {
    { file = sample_file, start_line = 1, old_lines = { "-- header" }, new_lines = {}, rationale = "" },
  }, false, function(ok)
    rejected = ok
  end)
  vim.cmd("tabclose")
  wait_for(function()
    return rejected ~= nil
  end, "closing the tab rejects")
  assert_eq(rejected, false, "closed tab = rejected")
  assert_eq(vim.fn.readfile(sample_file)[1], "-- header", "rejected diff left file alone")
  vim.api.nvim_list_uis = real_uis

  -- 7. Events -> statusline + User WispEvent.
  local seen = {}
  vim.api.nvim_create_autocmd("User", {
    pattern = "WispEvent",
    callback = function(ev)
      seen[#seen + 1] = ev.data.type
    end,
  })
  assert_eq(wisp.statusline(), "", "statusline empty before any run")
  rpc_call(sock_path, 10, "event", { type = "run_started", prompt = "fix it" })
  assert_eq(wisp.statusline(), "wisp ▸ thinking", "running")
  rpc_call(sock_path, 11, "event", { type = "tool", name = "edit_file" })
  assert_eq(wisp.statusline(), "wisp ▸ edit_file", "tool label")
  rpc_call(sock_path, 12, "event", { type = "advisor", trigger = "stuck", model = "big", done = false })
  assert_eq(wisp.statusline(), "wisp ▸ advisor (stuck)", "advisor label")
  rpc_call(sock_path, 13, "event", { type = "inference", tok_s = 18.24 })
  rpc_call(sock_path, 14, "event", { type = "run_finished", ok = true, steps = 3 })
  assert_eq(wisp.statusline(), "wisp ✓ 18.2 tok/s", "finished")
  assert_eq(#seen, 5, "User WispEvent fired per event")

  -- 8. Send + terminal command lines.
  local send = require("wisp.send")
  assert_eq(send.mention(sample_file, 12, 3), "@sample.lua:3-12 ", "range mention (normalized)")
  assert_eq(send.mention(sample_file), "@sample.lua ", "file mention")
  vim.cmd.edit(vim.fn.fnameescape(sample_file))
  vim.cmd("2,3WispSend")
  assert_eq(vim.fn.getreg('"'), "@sample.lua:2-3 ", "no terminal/tmux -> clipboard")
  local term = require("wisp.terminal")
  assert_eq(term.command_line("run fix the parser"), "'wisp-does-not-exist' run -- 'fix the parser'", "run quoted")
  assert_eq(term.command_line("status"), "'wisp-does-not-exist' status", "passthrough")

  -- 9. Terminal: opens a shell with WISP_IDE_SOCKET, :WispSend types into it.
  vim.o.shell = "sh"
  wisp.wisp("")
  assert(term.channel() ~= nil, "terminal shell running")
  vim.fn.chansend(term.channel(), "echo SOCK=$WISP_IDE_SOCKET\r")
  local term_buf = vim.api.nvim_get_current_buf()
  wait_for(function()
    return table.concat(vim.api.nvim_buf_get_lines(term_buf, 0, -1, false), "\n"):find("SOCK=" .. sock_path, 1, true) ~= nil
  end, "terminal inherits WISP_IDE_SOCKET")
  vim.cmd("stopinsert")
  term.hide()
  assert_eq(term.is_visible(), false, "terminal hidden")
  vim.cmd.edit(vim.fn.fnameescape(sample_file))
  vim.cmd("1WispSend")
  wait_for(function()
    return table.concat(vim.api.nvim_buf_get_lines(term_buf, 0, -1, false), "\n"):find("@sample.lua:1-1", 1, true) ~= nil
  end, "WispSend typed into the terminal")
  vim.cmd("stopinsert")
  term.hide()

  -- 10. FIM completion: request body, response parsing, curl args, ghost text accept.
  local complete = require("wisp.complete")
  local cbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(cbuf)
  vim.api.nvim_buf_set_lines(cbuf, 0, -1, false, { "fn main() {", "    let x = ", "}" })
  local req = complete.build_request(cbuf, 1, 12)
  assert_eq(req.input_prefix, "fn main() {\n", "prefix")
  assert_eq(req.prompt, "    let x = ", "line prefix")
  assert_eq(req.input_suffix, "\n}", "suffix")
  assert_eq(req.cache_prompt, true, "cache_prompt")
  local parsed = complete.parse_response(vim.json.encode({ content = "42;\n    println!(x);\n\n" }))
  assert_eq(table.concat(parsed, "|"), "42;|    println!(x);", "trailing blank lines dropped")
  assert_eq(complete.parse_response(vim.json.encode({ content = "  \n" })), nil, "whitespace-only ignored")
  local unix = complete.curl_args("unix:///run/fim.sock", "/infill", "{}", 3)
  assert_eq(unix[#unix], "http://localhost/infill", "unix URL")
  assert_eq(vim.tbl_contains(unix, "/run/fim.sock"), true, "unix socket flag")
  local http = complete.curl_args("http://127.0.0.1:8012/", "/health", nil, 2)
  assert_eq(http[#http], "http://127.0.0.1:8012/health", "http URL")
  complete._show(cbuf, 1, 12, parsed)
  assert_eq(complete.visible(), true, "ghost text shown")
  assert_eq(#vim.api.nvim_buf_get_extmarks(cbuf, -1, 0, -1, {}), 1, "one extmark")
  vim.api.nvim_win_set_cursor(0, { 2, 12 })
  complete.accept(false)
  assert_eq(vim.api.nvim_buf_get_lines(cbuf, 1, 3, false)[1], "    let x = 42;", "accepted line 1")
  assert_eq(vim.api.nvim_buf_get_lines(cbuf, 2, 3, false)[1], "    println!(x);", "accepted line 2")
  assert_eq(complete.visible(), false, "ghost text cleared")

  -- 11. Bridge stop removes socket + lockfile.
  vim.cmd("checkhealth wisp")
  local client = vim.lsp.get_client_by_id(lsp_client_id)
  if client then
    client:stop(true)
  end
  wisp.stop_server()
  assert_eq(vim.fn.filereadable(lock), 0, "lockfile removed")
  assert_eq(uv.fs_stat(sock_path), nil, "socket removed")
  print("ALL WISP.NVIM TESTS PASSED")
end

local ok, err = xpcall(run_tests, debug.traceback)
cleanup()
if not ok then
  io.stderr:write(tostring(err) .. "\n")
  os.exit(1)
end
