local M = {}

--- :checkhealth wisp
function M.check()
  vim.health.start("wisp.nvim")

  if vim.fn.has("nvim-0.12") == 1 then
    local v = vim.version()
    vim.health.ok(string.format("Neovim %d.%d.%d", v.major, v.minor, v.patch))
  else
    vim.health.error("Neovim >= 0.12 is required")
    return
  end

  local cfg = require("wisp.config").options
  local bin = cfg.wisp_bin or "wisp"
  if vim.fn.executable(bin) == 1 then
    local res = vim.system({ bin, "--version" }, { text = true }):wait()
    vim.health.ok(string.format("wisp: %s (%s)", bin, vim.trim((res.stdout or ""):gsub("\n", " "))))
  else
    vim.health.error("wisp executable not found: " .. tostring(bin), {
      "Put `wisp` on $PATH or set `wisp_bin` in require('wisp').setup({...})",
    })
  end

  vim.health.start("wisp.nvim: IDE bridge")
  local bridge = require("wisp.bridge")
  local sock = bridge.socket_path()
  if sock then
    vim.health.ok("IDE socket: " .. sock)
    local lock = bridge.lockfile_path()
    if vim.fn.filereadable(lock) == 1 then
      vim.health.ok("Lockfile: " .. lock .. " (`wisp run` under " .. vim.fn.getcwd(-1, -1) .. " finds this Neovim)")
    else
      vim.health.warn("Lockfile missing: " .. lock)
    end
  else
    vim.health.info("Bridge not started (auto_start_server = false); `:Wisp` starts it")
  end
  if vim.env.TMUX then
    vim.health.ok("tmux detected; :WispSend falls back to target " .. tostring(cfg.send.tmux_target))
  end
  local names = {}
  for _, c in ipairs(vim.lsp.get_clients()) do
    names[#names + 1] = c.name
  end
  if #names > 0 then
    vim.health.ok("LSP clients answering wisp: " .. table.concat(names, ", "))
  else
    vim.health.info("No LSP clients attached in this session")
  end

  vim.health.start("wisp.nvim: completion")
  local complete = require("wisp.complete")
  if not complete.is_enabled() then
    vim.health.info("Off (set `complete = { model = \"fim\" }`)")
    return
  end
  if vim.fn.executable("curl") == 0 then
    vim.health.error("curl not found (needed for completion requests)")
  end
  local endpoint = complete.endpoint() or cfg.complete.url
  if not endpoint and cfg.complete.model and vim.fn.executable(bin) == 1 then
    local res = vim.system({ bin, "--json", "server", "cmd", cfg.complete.model }, { text = true }):wait()
    local ok, report = pcall(vim.json.decode, res.stdout or "")
    endpoint = ok and type(report) == "table" and report.endpoint or nil
    if not endpoint then
      vim.health.error("models." .. cfg.complete.model .. ": " .. vim.trim(res.stderr or "no endpoint"))
      return
    end
  end
  local res = vim.system(complete.curl_args(endpoint, "/health", nil, 2), { text = true }):wait()
  if res.code == 0 then
    vim.health.ok("FIM server up: " .. endpoint)
  else
    vim.health.warn("FIM server down: " .. endpoint, { "Starts on first use, or run `wisp server start " .. tostring(cfg.complete.model) .. "`" })
  end
end

return M
