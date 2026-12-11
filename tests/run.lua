-- Headless test suite for wisp.nvim on Neovim >= 0.12.7.
-- Run with: nvim --clean --headless -l tests/run.lua

local uv = vim.uv
local root = uv.cwd()
vim.opt.runtimepath:prepend(root)

local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, "p")

local function cleanup()
  pcall(function()
    require("wisp").stop()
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

local function wait_idle(msg)
  assert(vim.wait(4000, function()
    return not require("wisp").status().running
  end, 20), msg or "run finished")
end

local function run_tests()
  -- 1. One command, help reachable.
  vim.cmd("runtime plugin/wisp.lua")
  assert_eq(vim.fn.exists(":Wisp"), 2, "command exists :Wisp")
  for _, old in ipairs({ "WispToggle", "WispRun", "WispAsk", "WispModel", "WispConfig" }) do
    assert_eq(vim.fn.exists(":" .. old), 0, "old command removed :" .. old)
  end
  vim.cmd("helptags " .. vim.fn.fnameescape(vim.fs.joinpath(root, "doc")))
  assert(#vim.api.nvim_get_runtime_file("doc/wisp.txt", false) == 1, "doc/wisp.txt reachable")

  -- 2. Stub wisp: records its args; `run` streams events (session ids s1, s2, ...).
  local stub_bin = vim.fs.joinpath(tmp_dir, "wisp-stub")
  vim.fn.writefile({
    "#!/usr/bin/env bash",
    'dir="$(dirname "$0")"',
    'if [[ "$1" == "--version" ]]; then echo "wisp 0.1.0-test"; exit 0; fi',
    'if [[ "$1" == "--json" && "$2" == "config" ]]; then',
    [[  printf '{"profile":"eco","init_lua":"/tmp/wisp-test/init.lua","machine":{"physical_cores":4,"total_ram_mib":8192},"models":["coder-3b","coder-14b"],"model_details":[{"key":"coder-3b","roles":["main"]},{"key":"coder-14b","roles":[]}]}\n']],
    "  exit 0",
    "fi",
    'if [[ "$1" == "--color" ]]; then echo "  machine   eco"; exit 0; fi',
    'if [[ "$1" == "--json" && "$2" == "run" ]]; then',
    '  echo "$@" > "$dir/last-args"',
    '  n=$(( $(cat "$dir/count" 2>/dev/null || echo 0) + 1 )); echo $n > "$dir/count"',
    [=[  if [[ $n == 1 ]]; then echo 'wisp: Lua config not applied, using defaults: unknown field `bogus`' >&2; fi]=],
    [[  printf '{"type":"session_started","session_id":"s%s","role":"main","model":"coder-3b","cwd":"."}\n' "$n"]],
    [=[  if [[ "$*" == *"--role main=coder-14b"* ]]; then printf '{"type":"model_switched","session_id":"s","role":"main","from":"coder-3b","to":"coder-14b"}\n'; fi]=],
    [=[  if [[ "$*" == *"--compact"* ]]; then printf '{"type":"context_compacted","session_id":"s","before_tokens":900,"after_tokens":120,"dropped_turns":4,"lua_summary":false}\n'; fi]=],
    [[  printf '{"type":"reasoning_delta","session_id":"s","text":"checking file\\nsecond thought"}\n']],
    [[  printf '{"type":"tool_call_observed","session_id":"s","call_id":"c1","name":"read_file","arguments_json":"{\\"path\\":\\"sample.lua\\"}"}\n']],
    [[  printf '{"type":"tool_result","session_id":"s","call_id":"c1","name":"read_file","truncated":false,"summary":"12 lines"}\n']],
    [[  printf '{"type":"assistant_started","session_id":"s","works_as":"worker","trigger":"delegate","model":"coder-14b"}\n']],
    [[  printf '{"type":"assistant_done","session_id":"s","works_as":"worker","trigger":"delegate","model":"coder-14b","question":"q","answer":"renamed foo","stats":null}\n']],
    -- Split a JSON line across two writes to check line buffering.
    [[  printf '{"type":"token_delta","ses']],
    [[  sleep 0.02]],
    [[  printf 'sion_id":"s","text":"Hello "}\n']],
    [[  printf '{"type":"token_delta","session_id":"s","text":"world"}\n']],
    [[  printf '{"type":"inference_completed","session_id":"s","stats":{"model":"coder-3b","backend":"llama_cpp","ttft_ms":12,"prompt_tokens":10,"prompt_eval_ms":5,"decode_tokens":20,"decode_ms":500,"cache_hit_tokens":4}}\n']],
    [[  printf '{"type":"session_finished","session_id":"s"}\n']],
    "  exit 0",
    "fi",
    "exit 0",
  }, stub_bin)
  uv.fs_chmod(stub_bin, tonumber("755", 8))
  local function last_args()
    return table.concat(vim.fn.readfile(vim.fs.joinpath(tmp_dir, "last-args")), "\n")
  end


  local sock_path = vim.fs.joinpath(tmp_dir, "test.sock")
  local wisp = require("wisp")
  wisp.setup({
    wisp_bin = stub_bin,
    socket_path = sock_path,
    auto_start_server = false,
  })
  assert_eq(wisp.ensure_server(), sock_path, "ensure_server returns configured socket")

  -- 3. Handshake & Snapshot over UDS.
  local sample_file = vim.fs.joinpath(tmp_dir, "sample.lua")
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
  assert_eq(hs.result.ide_name, "nvim", "handshake ide_name")
  assert_eq(hs.result.capabilities.diagnostics, true, "handshake diagnostics cap")

  local snap = rpc_call(sock_path, 2, "fetch_snapshot")
  assert(snap.ok, "fetch_snapshot ok")
  assert_eq(snap.result.cursor_line, 2, "snapshot cursor_line")
  assert_eq(snap.result.cursor_col, 3, "snapshot cursor_col")
  assert_eq(snap.result.diagnostics[1].message, "unused local", "snapshot diagnostic")

  -- 4. LSP query edge cases: vim.NIL hover, nested symbols, unsupported method fast-fail.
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

  -- 5. Safe hunk patching: line 1 insert with empty old_lines must NOT wipe existing file.
  local patch_res = rpc_call(sock_path, 6, "propose_diff", {
    file = sample_file,
    auto_approve = true,
    hunks = {
      {
        file = sample_file,
        start_line = 1,
        old_lines = {},
        new_lines = { "-- header" },
        rationale = "prepend header",
      },
    },
  })
  assert(patch_res.ok and patch_res.result.applied == true, "propose_diff applied")
  local updated_lines = vim.fn.readfile(sample_file)
  assert_eq(#updated_lines, 4, "existing lines preserved on line 1 insert")
  assert_eq(updated_lines[1], "-- header", "header inserted")
  assert_eq(updated_lines[2], "local a = 1", "original line 1 shifted to line 2")

  local denied_res = rpc_call(sock_path, 7, "propose_diff", {
    file = sample_file,
    auto_approve = false,
    hunks = {},
  })
  assert(denied_res.ok and denied_res.result.applied == false, "headless manual diff returns false")

  local reload_res = rpc_call(sock_path, 8, "reload_buffers", { files = { sample_file } })
  assert(reload_res.ok and reload_res.result.ok == true, "reload_buffers ok")


  -- 6. Chat turns: prompt, folded activity, answer; config error; quiet by default.
  local transcript = require("wisp.transcript")
  wisp.send("Explain sample.lua")
  wait_idle("first turn finished")
  local text = transcript.text()
  assert_contains(text, "› Explain sample.lua", "prompt rendered")
  assert_contains(text, "▸ 1 tool · assistant ×1 ✓", "activity line")
  assert_contains(text, "✓ read_file · 12 lines", "tool line updated in place")
  assert_contains(text, "✓ assistant (worker) · coder-14b", "assistant line inside the fold")
  assert_contains(text, "│ renamed foo", "assistant answer inside the fold")
  assert_contains(text, "Hello world", "split JSON token_delta reassembled")
  assert_contains(text, "coder-3b · 40.0 tok/s", "stats footer")
  assert_contains(text, "✗ config: unknown field `bogus`", "config error surfaced")
  assert(not text:find("session ·", 1, true), "verbose lines hidden by default")
  assert(not last_args():find("--continue", 1, true), "first turn starts a chat")

  -- The activity line is a closed fold in the panel.
  local panel = require("wisp.panel")
  local chat_win = panel.chat_win()
  assert(chat_win, "panel open after sending")
  local head_row
  for i, l in ipairs(vim.api.nvim_buf_get_lines(transcript.buf(), 0, -1, false)) do
    if l:find("▸ 1 tool", 1, true) then
      head_row = i
    end
  end
  vim.api.nvim_win_call(chat_win, function()
    assert(vim.fn.foldclosed(head_row) == head_row, "activity fold closed")
    assert(vim.fn.foldclosedend(head_row) > head_row, "details inside the fold")
  end)

  -- 7. Continuation, model switch + compaction, new chat.
  wisp.send("and the next line?")
  wait_idle("second turn")
  assert_contains(last_args(), "--continue s1", "second turn continues the chat")
  assert(not last_args():find("--compact", 1, true), "no compaction without a switch")

  vim.cmd("Wisp model main coder-14b")
  assert_eq(wisp.status().main, "coder-14b", ":Wisp model sets main")
  wisp.send("now with the bigger model")
  wait_idle("switched turn")
  local args = last_args()
  assert_contains(args, "--continue s2", "still the same chat")
  assert_contains(args, "--compact", "switch compacts the chat")
  assert_contains(args, "--role main=coder-14b", "role passed to wisp")
  text = transcript.text()
  assert_contains(text, "↻ main: coder-3b → coder-14b (coder-3b unloaded)", "switch shown")
  assert_contains(text, "↻ compacted 4 messages", "compaction shown")

  wisp.send("one more")
  wait_idle("after switch")
  assert(not last_args():find("--compact", 1, true), "compaction only once")

  require("wisp.prompt").buf()
  assert(require("wisp.commands").run_slash("/assistant worker"), "/assistant runs")
  assert_eq(wisp.status().works_as, "worker", "/assistant sets works_as")
  assert(require("wisp.commands").run_slash("/new"), "/new runs")
  assert_eq(transcript.text(), "", "/new clears the transcript")
  wisp.send("fresh")
  wait_idle("fresh chat")
  assert(not last_args():find("--continue", 1, true), "/new starts a new chat")
  assert_contains(last_args(), "--assistant worker", "works_as passed to wisp")

  -- 8. Completion for :Wisp, /commands, and @mentions.
  local cmds = require("wisp.commands")
  assert(vim.tbl_contains(cmds.complete("", "Wisp ", 5), "model"), ":Wisp completes subcommands")
  assert_eq(table.concat(cmds.complete("", "Wisp model ", 11), ","), "main,assistant", ":Wisp model completes roles")
  assert(vim.tbl_contains(cmds.complete("coder", "Wisp model main coder", 21), "coder-14b"), "model keys complete")
  local slash = require("wisp.prompt").command_items("mo")
  assert_eq(slash[1].word, "/model", "/ completion")
  local mentions = require("wisp.prompt").mention_items("")
  assert_eq(mentions[1].word, "@buffer", "@ completion starts with editor context")

  -- 9. Inline review: accept one hunk, reject the other.
  local real_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  local review_file = vim.fs.joinpath(tmp_dir, "review.lua")
  vim.fn.writefile({ "one", "two", "three", "four" }, review_file)
  local decision
  require("wisp.review").propose(review_file, {
    { start_line = 1, old_lines = { "one" }, new_lines = { "ONE" } },
    { start_line = 4, old_lines = { "four" }, new_lines = { "FOUR", "five" } },
  }, false, function(applied, edited)
    decision = { applied = applied, edited = edited }
  end)
  local rbuf = vim.api.nvim_get_current_buf()
  assert_eq(vim.api.nvim_buf_get_name(rbuf), vim.uv.fs_realpath(review_file) or review_file, "review opens the file")
  assert_eq(table.concat(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), ","), "ONE,two,three,FOUR,five", "proposal shown in the buffer")
  assert_eq(require("wisp.review").active().pending, 2, "two hunks pending")
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.api.nvim_feedkeys("ga", "mx", false)
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  vim.api.nvim_feedkeys("gr", "mx", false)
  assert(decision ~= nil, "review finished after both hunks")
  assert(decision.applied and decision.edited, "partly accepted = applied + edited")
  assert_eq(table.concat(vim.fn.readfile(review_file), ","), "ONE,two,three,four", "only the accepted hunk was written")
  assert_eq(require("wisp.review").active(), nil, "review closed")

  -- Approval float.
  local approved
  require("wisp.review").approve("shell", "run tests", "cargo test", function(ok)
    approved = ok
  end)
  vim.api.nvim_feedkeys("y", "mx", false)
  assert_eq(approved, true, "approval float approves with y")
  vim.api.nvim_list_uis = real_uis

  -- 10. While in the prompt, wisp still sees the code file.
  panel.open({ focus = true })
  local snap = rpc_call(sock_path, 9, "fetch_snapshot")
  assert(snap.ok, "fetch_snapshot from the panel ok")
  assert(snap.result.active_file ~= vim.NIL and not tostring(snap.result.active_file):match("^wisp://"), "snapshot keeps the code file")

  -- 10b. Sidebar on the right by default, compact winbar, soft file chip.
  local chat_w, prompt_w = panel.chat_win(), panel.prompt_win()
  local chat_pos, prompt_pos = vim.api.nvim_win_get_position(chat_w), vim.api.nvim_win_get_position(prompt_w)
  assert(chat_pos[2] > 0, "sidebar is on the right")
  assert_eq(prompt_pos[2], chat_pos[2], "prompt sits in the sidebar column")
  assert(prompt_pos[1] > chat_pos[1], "prompt below the transcript")
  assert_eq(vim.api.nvim_win_get_width(chat_w), panel.panel_size(), "sidebar width")
  assert_contains(vim.wo[prompt_w].winbar, "⏎ send · @ · / · q", "narrow prompt winbar")
  assert_contains(require("wisp.prompt").chips_label(), "⌁ ", "soft file chip attached on focus")

  -- 10c. Bottom position still works.
  panel.close()
  wisp.config.ui.position = "bottom"
  panel.open()
  assert_eq(vim.api.nvim_win_get_width(panel.chat_win()), vim.o.columns, "bottom panel spans the width")
  panel.close()
  wisp.config.ui.position = "right"

  -- 10d. Quick ask at the cursor: answer goes to the panel, cursor stays in the code.
  vim.cmd.edit(vim.fn.fnameescape(sample_file))
  local code_win = vim.api.nvim_get_current_win()
  vim.cmd("Wisp ask")
  local ask = require("wisp.ask")
  assert(ask.is_open(), "ask float opens")
  vim.cmd("stopinsert")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "what does b do" })
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "mx", false)
  assert(not ask.is_open(), "ask float closes on send")
  assert_eq(vim.api.nvim_get_current_win(), code_win, "focus back in the code window")
  wait_idle("ask run finished")
  assert_contains(last_args(), "what does b do", "ask prompt sent")
  assert_contains(last_args(), "sample.lua", "ask carries the current file")
  assert(panel.is_open(), "answer shown in the panel")

  -- 11. Health check runs.
  vim.cmd("checkhealth wisp")

  local client = vim.lsp.get_client_by_id(lsp_client_id)
  if client then
    client:stop(true)
  end
  print("ALL WISP.NVIM TESTS PASSED")
end

local ok, err = xpcall(run_tests, debug.traceback)
cleanup()
if not ok then
  io.stderr:write(tostring(err) .. "\n")
  os.exit(1)
end
