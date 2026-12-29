-- Small approval menu over the prompt, for requests without a diff.
local ui = require("claude.ui")
local util = require("claude.util")

local M = {}
local current ---@type {req:table, win:integer, restore:fun()}?

local ns = vim.api.nvim_create_namespace("claude_menu")

function M.is_open(req)
  return current ~= nil and (not req or current.req == req)
end

function M.close()
  local c = current
  if not c then
    return
  end
  current = nil
  if vim.api.nvim_win_is_valid(c.win) then
    vim.api.nvim_win_close(c.win, true)
  end
  c.restore()
end

---@param req table pending request, see approve.lua
---@param decide fun(req:table, decision:"allow"|"always"|"deny")
function M.open(req, decide)
  M.close()
  local restore = util.keep_focus()
  local width = vim.api.nvim_win_get_width(ui.input)
  local decisions = { a = "allow", A = "always", r = "deny" }
  local lines, marks, choices = {}, {}, {}
  for _, k in ipairs(req.keys) do
    if decisions[k[1]] then
      choices[#choices + 1] = decisions[k[1]]
      lines[#lines + 1] = util.truncate(("  %s  %s"):format(k[1], k[2]:gsub("\n", " ")), width)
      marks[#marks + 1] = #lines - 1
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  for _, row in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, row, 2, { end_col = 3, hl_group = "ClaudeKey" })
  end

  vim.cmd.stopinsert()
  -- cover the prompt, bottom edges aligned
  local pos = vim.api.nvim_win_get_position(ui.input)
  local bottom = pos[1] + vim.api.nvim_win_get_height(ui.input)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(0, bottom - #lines),
    col = pos[2],
    width = width,
    height = #lines,
    style = "minimal",
    border = "rounded",
    title = { { " Allow this? ", "ClaudePending" } },
    footer = { { " ⏎ choose · Esc later ", "ClaudeDim" } },
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].cursorline = true
  vim.wo[win].winhighlight = "CursorLine:PmenuSel"
  vim.wo[win].wrap = false
  current = { req = req, win = win, restore = restore }

  -- ignore keys that were typed before the menu appeared
  local opened = vim.uv.now()
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, function()
      vim.uv.update_time()
      if vim.uv.now() - opened > 400 then
        fn()
      end
    end, { buffer = buf, nowait = true, desc = desc })
  end
  local function choose(decision)
    if vim.tbl_contains(choices, decision) then
      M.close()
      -- after focus is back in the prompt
      vim.defer_fn(function()
        decide(req, decision)
      end, 40)
    end
  end
  for lhs, decision in pairs({ a = "allow", y = "allow", A = "always", r = "deny", n = "deny" }) do
    map(lhs, function()
      choose(decision)
    end, decision)
  end
  map("<CR>", function()
    choose(choices[vim.api.nvim_win_get_cursor(win)[1]])
  end, "Choose")
  map("<Tab>", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    vim.api.nvim_win_set_cursor(win, { row % #lines + 1, 0 })
  end, "Next choice")
  map("<Esc>", M.close, "Decide later")
  map("q", M.close, "Decide later")
end

return M
