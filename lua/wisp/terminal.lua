-- A toggleable terminal running your shell, where you use the real `wisp` CLI.
-- `WISP_IDE_SOCKET` is inherited, so `wisp run` inside it always talks to this Neovim.
local M = {}

local cfg = require("wisp.config")

local state = { buf = nil, win = nil, chan = nil }

local function size(total)
  local s = cfg.options.terminal.size or 0.3
  return math.max(5, s < 1 and math.floor(total * s) or math.floor(s))
end

local function job_alive()
  return state.chan and pcall(vim.fn.jobpid, state.chan)
end

local function open_window()
  local pos = cfg.options.terminal.position or "bottom"
  if pos == "float" then
    local w = math.floor(vim.o.columns * 0.8)
    local h = math.floor(vim.o.lines * 0.7)
    state.win = vim.api.nvim_open_win(state.buf, true, {
      relative = "editor",
      width = w,
      height = h,
      row = math.floor((vim.o.lines - h) / 2) - 1,
      col = math.floor((vim.o.columns - w) / 2),
      border = "rounded",
      title = " wisp ",
      title_pos = "center",
    })
  else
    local vertical = pos == "right"
    state.win = vim.api.nvim_open_win(state.buf, true, {
      split = vertical and "right" or "below",
      win = -1,
      width = vertical and size(vim.o.columns) or nil,
      height = (not vertical) and size(vim.o.lines) or nil,
    })
  end
  vim.wo[state.win].number = false
  vim.wo[state.win].relativenumber = false
  vim.wo[state.win].signcolumn = "no"
  vim.wo[state.win].winfixheight = true
end

--- Is the wisp terminal shown in some window?
function M.is_visible()
  return state.win ~= nil and vim.api.nvim_win_is_valid(state.win) and vim.api.nvim_win_get_buf(state.win) == state.buf
end

--- Terminal job channel, if the shell is running.
function M.channel()
  return job_alive() and state.chan or nil
end

--- Show the terminal (starting the shell if needed) and focus it.
function M.open()
  if M.is_visible() then
    vim.api.nvim_set_current_win(state.win)
  else
    local fresh = not (state.buf and vim.api.nvim_buf_is_valid(state.buf) and job_alive())
    if fresh then
      state.buf = vim.api.nvim_create_buf(false, true)
    end
    open_window()
    if fresh then
      local sock = require("wisp.bridge").socket_path()
      state.chan = vim.fn.jobstart({ vim.o.shell }, {
        term = true,
        env = sock and { WISP_IDE_SOCKET = sock } or nil,
        on_exit = function()
          state.chan = nil
        end,
      })
      vim.bo[state.buf].bufhidden = "hide"
      pcall(vim.api.nvim_buf_set_name, state.buf, "wisp://terminal")
      vim.keymap.set("t", "<C-q>", M.hide, { buffer = state.buf, desc = "wisp: hide terminal" })
    end
  end
  vim.cmd("startinsert")
end

function M.hide()
  if M.is_visible() then
    if #vim.api.nvim_tabpage_list_wins(0) > 1 then
      vim.api.nvim_win_hide(state.win)
    end
  end
  state.win = nil
end

function M.toggle()
  if M.is_visible() and vim.api.nvim_get_current_win() == state.win then
    M.hide()
  else
    M.open()
  end
end

--- Shell line for `:Wisp <args>`: `run`/`ask` get their prompt quoted, the rest passes through.
function M.command_line(args)
  local bin = cfg.options.wisp_bin or "wisp"
  local sub, rest = vim.trim(args or ""):match("^(%S+)%s*(.*)$")
  if not sub then
    return vim.fn.shellescape(bin)
  end
  if (sub == "run" or sub == "ask") and rest ~= "" and not rest:match("^%-") then
    return string.format("%s %s -- %s", vim.fn.shellescape(bin), sub, vim.fn.shellescape(rest))
  end
  return string.format("%s %s", vim.fn.shellescape(bin), vim.trim(args))
end

--- Open the terminal and type `text` (with `submit`, press Enter).
function M.send(text, submit)
  M.open()
  local chan = M.channel()
  if not chan then
    return false
  end
  vim.fn.chansend(chan, text .. (submit and "\r" or ""))
  return true
end

--- `:Wisp` (toggle) / `:Wisp <args>` (run `wisp <args>` in the terminal).
function M.run(args)
  if not args or vim.trim(args) == "" then
    return M.toggle()
  end
  M.send(M.command_line(args), true)
end

return M
