-- Native diff review: each proposed edit opens a tab with a real `:diffthis` split.
-- Left = the file as it is now, right = wisp's proposal (editable). `ga` accepts the right side
-- (including your own tweaks), `gr` / `q` / closing the tab rejects.
local M = {}

local cfg = require("wisp.config")
local bridge = require("wisp.bridge")

local queue = {}
local active = nil

local function finish(applied, edited)
  local cur = active
  if not cur or cur.done then
    return
  end
  cur.done = true
  active = nil
  if cur.tab and vim.api.nvim_tabpage_is_valid(cur.tab) then
    local tabnr = vim.api.nvim_tabpage_get_number(cur.tab)
    if #vim.api.nvim_list_tabpages() > 1 then
      pcall(vim.cmd, "tabclose " .. tabnr)
    end
  end
  if cur.proposed_buf and vim.api.nvim_buf_is_valid(cur.proposed_buf) then
    pcall(vim.api.nvim_buf_delete, cur.proposed_buf, { force = true })
  end
  cur.cb(applied, edited)
  vim.schedule(M._next)
end

local function accept()
  local cur = active
  if not cur then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(cur.proposed_buf, 0, -1, false)
  local edited = not vim.deep_equal(lines, cur.proposed)
  local ok = bridge.write_lines(cur.file, lines)
  if not ok then
    vim.notify("wisp: failed writing " .. cur.file, vim.log.levels.ERROR)
  end
  finish(ok, edited)
end

local function open(item)
  active = item
  local abs = vim.fn.fnamemodify(item.file, ":p")
  local rel = vim.fn.fnamemodify(abs, ":.")
  local current = bridge.read_lines(abs)
  item.proposed = bridge.apply_hunks(current, item.hunks)

  vim.cmd("tabnew")
  item.tab = vim.api.nvim_get_current_tabpage()
  if vim.fn.filereadable(abs) == 1 or bridge.loaded_buf(abs) then
    vim.cmd("edit " .. vim.fn.fnameescape(abs))
  else
    vim.bo.buftype = "nofile"
    vim.bo.bufhidden = "wipe"
    vim.api.nvim_buf_set_name(0, "wisp://new/" .. rel)
  end
  local left_buf = vim.api.nvim_get_current_buf()
  local ft = vim.bo[left_buf].filetype
  if ft == "" then
    ft = vim.filetype.match({ filename = abs }) or ""
  end
  vim.cmd("diffthis")

  vim.cmd("rightbelow vnew")
  local buf = vim.api.nvim_get_current_buf()
  item.proposed_buf = buf
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_name(buf, "wisp://proposed/" .. rel)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, item.proposed)
  vim.bo[buf].modified = false
  if ft ~= "" then
    vim.bo[buf].filetype = ft
  end
  vim.cmd("diffthis")
  vim.wo.winbar = string.format(
    "%%#WispDiffTitle# wisp%%* %s · %d hunk%s   %%#Comment#ga accept · gr reject · edit freely%%*",
    rel,
    #item.hunks,
    #item.hunks == 1 and "" or "s"
  )

  for _, b in ipairs({ left_buf, buf }) do
    local o = { buffer = b, nowait = true, silent = true }
    vim.keymap.set("n", "ga", accept, vim.tbl_extend("force", o, { desc = "wisp: accept proposal" }))
    vim.keymap.set("n", "gr", function()
      finish(false, false)
    end, vim.tbl_extend("force", o, { desc = "wisp: reject proposal" }))
  end
  vim.keymap.set("n", "q", function()
    finish(false, false)
  end, { buffer = buf, nowait = true, silent = true, desc = "wisp: reject proposal" })
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      vim.bo[buf].modified = false
      vim.schedule(accept)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      if active == item and not item.done then
        item.proposed_buf = nil
        vim.schedule(function()
          if active == item then
            finish(false, false)
          end
        end)
      end
    end,
  })
  vim.cmd("normal! gg]c")
end

function M._next()
  if active or #queue == 0 then
    return
  end
  open(table.remove(queue, 1))
end

--- Review a proposal; `cb(applied, edited)` is called exactly once.
function M.review(file, hunks, auto_approve, cb)
  local o = cfg.options
  if type(o.on_diff_proposal) == "function" then
    return cb(o.on_diff_proposal(file, hunks, auto_approve) == true, false)
  end
  if auto_approve or o.auto_approve then
    return cb(bridge.write_lines(file, bridge.apply_hunks(bridge.read_lines(file), hunks)), false)
  end
  if #vim.api.nvim_list_uis() == 0 then
    return cb(false, false)
  end
  queue[#queue + 1] = { file = file, hunks = hunks, cb = cb }
  M._next()
end

--- Ask to approve a command or action; `cb(approved)`.
function M.approve(kind, summary, detail, cb)
  local o = cfg.options
  if type(o.on_approval) == "function" then
    return cb(o.on_approval(kind, summary, detail) == true)
  end
  if o.auto_approve then
    return cb(true)
  end
  if #vim.api.nvim_list_uis() == 0 then
    return cb(false)
  end
  local detail_lines = vim.split(detail or "", "\n", { trimempty = true })
  local prompt = string.format("wisp %s: %s", kind or "action", summary or "")
  if #detail_lines > 0 then
    prompt = prompt .. "\n" .. table.concat(vim.list_slice(detail_lines, 1, 6), "\n")
  end
  vim.ui.select({ "Approve", "Deny" }, { prompt = prompt }, function(choice)
    cb(choice == "Approve")
  end)
end

--- Number of proposals waiting (including the open one).
function M.pending()
  return #queue + (active and 1 or 0)
end

return M
