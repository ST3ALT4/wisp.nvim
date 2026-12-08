local M = {}

local uv = vim.uv

--- Run Neovim :checkhealth diagnostics for wisp.nvim.
function M.check()
  vim.health.start("wisp.nvim")

  if vim.fn.has("nvim-0.12") == 1 then
    local v = vim.version()
    vim.health.ok(string.format("Neovim %d.%d.%d", v.major, v.minor, v.patch))
  else
    vim.health.error("Neovim >= 0.12 is required")
    return
  end

  local ok_wisp, wisp = pcall(require, "wisp")
  if not ok_wisp then
    vim.health.error("Failed to load lua/wisp/init.lua: " .. tostring(wisp))
    return
  end

  local bin = wisp.config.wisp_bin or "wisp"
  if vim.fn.executable(bin) == 1 then
    local res = vim.system({ bin, "--version" }, { text = true }):wait()
    local ver = vim.trim((res.stdout or ""):gsub("\n", " "))
    if res.code == 0 and ver ~= "" then
      vim.health.ok(string.format("wisp executable: %s (%s)", bin, ver))
    else
      vim.health.ok("wisp executable found: " .. bin)
    end
  else
    vim.health.error("wisp executable not found: " .. tostring(bin), {
      "Install `wisp` on $PATH or configure `wisp_bin` via `require('wisp').setup({ wisp_bin = '...' })`",
    })
  end

  local sock_dir = vim.env.XDG_RUNTIME_DIR or vim.fn.stdpath("run") or "/tmp"
  if vim.fn.isdirectory(sock_dir) == 1 and uv.fs_access(sock_dir, "RWX") then
    vim.health.ok("Socket directory writable: " .. sock_dir)
  else
    vim.health.warn("Socket directory not writable, will fall back to /tmp: " .. tostring(sock_dir))
  end

  local status = wisp.status()
  if status.socket_path then
    vim.health.ok("Active IDE socket: " .. status.socket_path)
  else
    vim.health.info("IDE socket not started yet (starts on setup() or :WispRun / :WispSocket)")
  end

  local clients = vim.lsp.get_clients()
  if #clients > 0 then
    local names = {}
    for _, c in ipairs(clients) do
      names[#names + 1] = c.name
    end
    vim.health.ok("Attached Neovim LSP clients: " .. table.concat(names, ", "))
  else
    vim.health.info("No active Neovim LSP clients attached in current session")
  end
end

return M
