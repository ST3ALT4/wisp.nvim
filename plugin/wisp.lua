if vim.g.loaded_wisp_nvim then
  return
end
vim.g.loaded_wisp_nvim = true

local function wisp()
  return require("wisp")
end

vim.api.nvim_create_user_command("WispRun", function(opts)
  wisp().run(opts.args, { range = opts.range, line1 = opts.line1, line2 = opts.line2 })
end, { nargs = "*", range = true, desc = "Run wisp agent attached to current Neovim IDE socket" })

vim.api.nvim_create_user_command("WispAsk", function(opts)
  wisp().ask(opts.args)
end, { nargs = "*", desc = "Run single-turn wisp ask" })

vim.api.nvim_create_user_command("WispDoctor", function()
  wisp().doctor()
end, { desc = "Run wisp doctor hardware & backend diagnostics" })

vim.api.nvim_create_user_command("WispStop", function()
  wisp().stop()
end, { desc = "Stop running wisp job" })

vim.api.nvim_create_user_command("WispSocket", function()
  local sock = wisp().ensure_server()
  vim.notify("wisp.nvim socket: " .. tostring(sock), vim.log.levels.INFO)
end, { desc = "Ensure and print the active wisp.nvim IDE socket path" })
