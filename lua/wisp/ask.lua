--- Quick question at the cursor: a small float under the cursor. The question goes to the chat
--- with the selection (or the current file) attached; the answer streams into the panel while
--- the cursor stays in the code.
local M = {}

local state = { win = nil, buf = nil, from = nil }

local function valid_win(w)
  return w ~= nil and vim.api.nvim_win_is_valid(w)
end

local function close()
  local win = state.win
  state.win = nil
  if valid_win(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
  if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
    vim.cmd("stopinsert")
  end
  if valid_win(state.from) then
    vim.api.nvim_set_current_win(state.from)
  end
end

local function submit()
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    return
  end
  local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(state.buf, 0, -1, false), "\n"))
  close()
  if text == "" then
    return
  end
  if text:sub(1, 1) == "/" and require("wisp.commands").run_slash(text) then
    return
  end
  require("wisp.prompt").send(text)
end

--- Is the ask float open?
function M.is_open()
  return valid_win(state.win)
end

--- Open the float under the cursor. Chips already attached (e.g. from `:'<,'>Wisp ask`) ride along.
function M.open()
  if require("wisp.job").running() then
    vim.notify("wisp: still running (:Wisp stop to cancel)", vim.log.levels.WARN)
    return
  end
  if M.is_open() then
    vim.api.nvim_set_current_win(state.win)
    return
  end
  local prompt = require("wisp.prompt")
  state.from = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(state.from).relative ~= "" then
    state.from = select(2, require("wisp.panel").code_target())
  end
  prompt.refresh_auto_chip()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "wisp_prompt"
  state.buf = buf

  local width = math.max(20, math.min(64, vim.o.columns - 4))
  local chips = vim.trim(prompt.chips_label():gsub("^ctx: ", ""))
  if vim.fn.strdisplaywidth(chips) > width - 4 then
    chips = vim.fn.strcharpart(chips, 0, width - 5) .. "…"
  end
  local win_opts = {
    relative = "cursor",
    row = 1,
    col = 0,
    width = width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = " ask wisp ",
    title_pos = "left",
  }
  if chips ~= "" then
    win_opts.footer = " " .. chips .. " "
    win_opts.footer_pos = "right"
  end
  state.win = vim.api.nvim_open_win(buf, true, win_opts)
  vim.wo[state.win].wrap = true

  local function map(modes, lhs, fn, desc)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, silent = true, nowait = true, desc = "wisp ask: " .. desc })
  end
  local suggest = require("wisp.suggest")
  map({ "n", "i" }, "<CR>", function()
    if suggest.visible() then
      suggest.accept()
      return
    end
    submit()
  end, "send")
  map("i", "<C-j>", function()
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "n", false)
  end, "new line")
  map({ "n", "i" }, "<C-c>", close, "cancel")
  map("n", "<Esc>", close, "cancel")
  map("n", "q", close, "cancel")

  -- Grow with the text, up to 5 rows.
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function()
      if valid_win(state.win) then
        local rows = 0
        for _, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
          rows = rows + math.max(1, math.ceil(vim.fn.strdisplaywidth(l) / width))
        end
        vim.api.nvim_win_set_height(state.win, math.min(5, math.max(1, rows)))
      end
    end,
  })
  suggest.attach(buf, prompt.complete_now)
  for lhs, delta in pairs({ ["<Up>"] = -1, ["<Down>"] = 1 }) do
    map("i", lhs, function()
      if suggest.visible() then
        suggest.move(delta)
      else
        vim.api.nvim_feedkeys(vim.keycode(lhs), "n", false)
      end
    end, "move in suggestions")
  end
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(function()
        if valid_win(state.win) and vim.api.nvim_get_current_win() ~= state.win then
          pcall(vim.api.nvim_win_close, state.win, true)
          state.win = nil
        end
      end)
    end,
  })
  vim.cmd("startinsert")
end

return M
