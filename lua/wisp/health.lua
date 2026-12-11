local M = {}

local uv = vim.uv

--- Check that wisp's init.lua applies, and report what it resolves to.
---@param wisp table the `wisp` module
function M.check_config(wisp)
  vim.health.start("wisp config")
  local report, stderr = wisp.config_report()
  if not report then
    vim.health.error("`wisp --json config show` failed: " .. tostring(stderr))
    return
  end

  local init = report.init_lua
  local bad = (stderr or ""):match("Lua config not applied[^\n]*")
  if bad then
    vim.health.error(bad, {
      "wisp is running on its defaults. Fix the error in " .. tostring(init or "init.lua") .. " (`:Wisp config edit`).",
    })
  elseif type(init) == "string" and init ~= "" then
    vim.health.ok("init.lua applied: " .. init)
  else
    vim.health.info("No init.lua; wisp uses its defaults (`wisp config init` writes one)")
  end

  local machine = report.machine or {}
  vim.health.info(string.format(
    "machine: %s · %s cores · %.1f GiB RAM",
    tostring(report.profile or "?"),
    tostring(machine.physical_cores or "?"),
    (tonumber(machine.total_ram_mib) or 0) / 1024
  ))

  local models = report.model_details or {}
  local used = {}
  for _, m in ipairs(models) do
    if type(m.roles) == "table" and #m.roles > 0 then
      used[#used + 1] = string.format("%s (%s)", m.key, table.concat(m.roles, ", "))
    end
  end
  if #models == 0 then
    vim.health.warn("No models configured", { "Add `backends = { laptop = { dirs = { \"~/models\" } } }` to init.lua" })
  else
    vim.health.ok(string.format("%d model(s); in use: %s", #models, #used > 0 and table.concat(used, "; ") or "none"))
  end

  -- Models chosen in Neovim (`:Wisp model`, `setup({ roles })`): wisp accepts a key or a
  -- unique part of one.
  local status = wisp.status()
  for _, role in ipairs({ "main", "assistant" }) do
    local chosen = status[role]
    if chosen then
      local hits = 0
      for _, m in ipairs(models) do
        if m.key == chosen then
          hits = 1
          break
        end
        if m.key:lower():find(chosen:lower(), 1, true) then
          hits = hits + 1
        end
      end
      if hits == 1 then
        vim.health.ok(string.format("%s in Neovim: %s", role, chosen))
      else
        vim.health.warn(string.format("%s in Neovim: `%s` matches %d models", role, chosen, hits), {
          "Pick one with `:Wisp model " .. role .. "`",
        })
      end
    end
  end

  if type(init) == "string" and init ~= "" then
    local dir = vim.fs.dirname(init)
    local luarc = vim.fs.joinpath(dir, ".luarc.json")
    local meta = vim.fs.joinpath(dir, "lua", "wisp_meta.lua")
    if vim.fn.filereadable(luarc) == 1 and vim.fn.filereadable(meta) == 1 then
      vim.health.ok("lua_ls types for init.lua: " .. meta)
    else
      vim.health.warn("No lua_ls types next to init.lua (hover/completion for wisp.setup)", {
        "Run `wisp config init` to write .luarc.json and lua/wisp_meta.lua (it keeps an existing init.lua)",
      })
    end
  end
end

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

  local bin = require("wisp.config").apply().wisp_bin or "wisp"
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
    vim.health.info("IDE socket not started yet (starts on setup() or the first prompt)")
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

  if vim.fn.executable(bin) == 1 then
    M.check_config(wisp)
  end
end

return M
