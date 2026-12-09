-- `:WispSessions`: pick a past run and read its transcript.
local M = {}

local cfg = require("wisp.config")

local function open_transcript(id, lines)
  vim.cmd("tabnew")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, "wisp://session/" .. id)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "wisplog"
  vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = buf, silent = true })
end

--- Label for a session in the picker. Pure.
function M.format_item(s)
  local when = s.created_at and os.date("%m-%d %H:%M", s.created_at) or "?"
  local title = (s.title or ""):gsub("%s+", " ")
  if #title > 70 then
    title = title:sub(1, 69) .. "…"
  end
  return string.format("%s  %s  %s", when, title, vim.fn.fnamemodify(s.cwd or "", ":~"))
end

function M.pick()
  local bin = cfg.options.wisp_bin or "wisp"
  vim.system({ bin, "--json", "sessions", "list", "--limit", "50" }, { text = true }, function(res)
    vim.schedule(function()
      local ok, list = pcall(vim.json.decode, res.stdout or "")
      if res.code ~= 0 or not ok or type(list) ~= "table" then
        vim.notify("wisp: sessions list failed: " .. vim.trim(res.stderr or ""), vim.log.levels.ERROR)
        return
      end
      if #list == 0 then
        vim.notify("wisp: no sessions yet")
        return
      end
      vim.ui.select(list, { prompt = "wisp sessions", format_item = M.format_item }, function(item)
        if not item then
          return
        end
        vim.system({ bin, "--json", "sessions", "show", item.id }, { text = true }, function(r)
          vim.schedule(function()
            local dok, lines = pcall(vim.json.decode, r.stdout or "")
            if r.code ~= 0 or not dok or type(lines) ~= "table" then
              vim.notify("wisp: sessions show failed: " .. vim.trim(r.stderr or ""), vim.log.levels.ERROR)
              return
            end
            open_transcript(item.id, lines)
          end)
        end)
      end)
    end)
  end)
end

return M
