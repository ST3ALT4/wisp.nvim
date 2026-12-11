if vim.fn.has("nvim-0.12") == 0 then
  vim.notify("wisp.nvim requires Neovim >= 0.12", vim.log.levels.WARN)
  return
end

if vim.g.loaded_wisp_nvim then
  return
end
vim.g.loaded_wisp_nvim = true

vim.api.nvim_create_user_command("Wisp", function(opts)
  require("wisp").config = require("wisp.config").apply()
  require("wisp.commands").dispatch(opts)
end, {
  nargs = "*",
  range = true,
  complete = function(lead, line, pos)
    return require("wisp.commands").complete(lead, line, pos)
  end,
  desc = "wisp: toggle the panel, send a prompt, or run a subcommand (model, assistant, new, stop, compact, config, doctor)",
})

if vim.g.wisp ~= nil then
  vim.api.nvim_create_autocmd("VimEnter", {
    group = vim.api.nvim_create_augroup("WispNvimAutoStart", { clear = true }),
    once = true,
    callback = function()
      require("wisp").setup({})
    end,
  })
end
