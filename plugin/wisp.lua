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

local subcommands = { "run", "ask", "status", "doctor", "sessions", "server", "config", "daemon" }

vim.api.nvim_create_user_command("Wisp", function(opts)
  wisp().wisp(opts.args)
end, {
  nargs = "*",
  desc = "Toggle the wisp terminal, or run `wisp <args>` in it",
  complete = function(arg_lead, cmdline)
    if cmdline:match("^%S+%s+%S+%s") then
      return {}
    end
    return vim.tbl_filter(function(s)
      return s:find(arg_lead, 1, true) == 1
    end, subcommands)
  end,
})

vim.api.nvim_create_user_command("WispSend", function(opts)
  wisp().send(opts)
end, { range = true, desc = "Type @file[:L1-L2] into the wisp CLI prompt" })

vim.api.nvim_create_user_command("WispSessions", function()
  wisp().sessions()
end, { desc = "Pick a past wisp session and read its transcript" })

vim.api.nvim_create_user_command("WispComplete", function(opts)
  wisp().complete(opts.args)
end, {
  nargs = "?",
  complete = function()
    return { "toggle", "enable", "disable", "status" }
  end,
  desc = "Inline FIM completion on/off",
})

vim.api.nvim_create_user_command("WispDoctor", function()
  wisp().wisp("doctor")
end, { desc = "Run `wisp doctor` in the wisp terminal" })
