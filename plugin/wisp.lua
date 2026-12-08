if vim.fn.has("nvim-0.12") == 0 then
  vim.notify("wisp.nvim requires Neovim >= 0.12", vim.log.levels.WARN)
  return
end

if vim.g.loaded_wisp_nvim then
  return
end
vim.g.loaded_wisp_nvim = true

local function wisp()
  return require("wisp")
end

vim.api.nvim_create_user_command("WispToggle", function(opts)
  local range_opts = opts.range > 0
      and { range = opts.range, line1 = opts.line1, line2 = opts.line2, bufnr = vim.api.nvim_get_current_buf() }
    or nil
  wisp().toggle(range_opts)
end, { range = true, desc = "Toggle the wisp agent sidebar" })

vim.api.nvim_create_user_command("WispRun", function(opts)
  wisp().run(opts.args, {
    range = opts.range,
    line1 = opts.line1,
    line2 = opts.line2,
    bufnr = vim.api.nvim_get_current_buf(),
  })
end, { nargs = "*", range = true, desc = "Run wisp agent attached to current Neovim IDE socket" })

vim.api.nvim_create_user_command("WispAsk", function(opts)
  wisp().ask(opts.args, {
    range = opts.range,
    line1 = opts.line1,
    line2 = opts.line2,
    bufnr = vim.api.nvim_get_current_buf(),
  })
end, { nargs = "*", range = true, desc = "Run single-turn wisp ask" })

vim.api.nvim_create_user_command("WispDoctor", function()
  wisp().doctor()
end, { desc = "Run wisp doctor hardware & backend diagnostics" })

vim.api.nvim_create_user_command("WispStop", function()
  wisp().stop()
end, { desc = "Stop running wisp job" })

vim.api.nvim_create_user_command("WispClear", function()
  wisp().clear()
end, { desc = "Clear the wisp chat transcript" })

vim.api.nvim_create_user_command("WispSocket", function()
  local sock = wisp().ensure_server()
  vim.notify("wisp.nvim socket: " .. tostring(sock), vim.log.levels.INFO)
end, { desc = "Ensure and print the active wisp.nvim IDE socket path" })

if vim.g.wisp ~= nil then
  vim.api.nvim_create_autocmd("VimEnter", {
    group = vim.api.nvim_create_augroup("WispNvimAutoStart", { clear = true }),
    once = true,
    callback = function()
      local mod = wisp()
      mod.setup({})
    end,
  })
end
