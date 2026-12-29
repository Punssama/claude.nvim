-- Side-by-side review of a proposed edit in its own tab.
local util = require("claude.util")

local M = {}
local current ---@type {req:table, tab:integer, back:integer, insert:boolean}?

local function replace(text, old, new, all)
  local from, to = text:find(old, 1, true)
  if not from then
    return nil
  end
  local out, pos = {}, 1
  while from do
    out[#out + 1] = text:sub(pos, from - 1)
    out[#out + 1] = new
    pos = to + 1
    if not all then
      break
    end
    from, to = text:find(old, pos, true)
  end
  out[#out + 1] = text:sub(pos)
  return table.concat(out)
end

--- Text before and after the edit. `partial` means only the snippets could be compared.
---@return string old, string new, boolean? partial
function M.texts(tool, input)
  local old = util.read_file(input.file_path) or ""
  if tool == "Write" then
    return old, input.content or ""
  end
  local new = old
  for _, e in ipairs(input.edits or { input }) do
    if e.old_string == "" then
      new = e.new_string or ""
    else
      local next_text = replace(new, e.old_string or "", e.new_string or "", e.replace_all)
      if not next_text then
        return input.old_string or "", input.new_string or "", true
      end
      new = next_text
    end
  end
  return old, new
end

local function scratch(text, name, path)
  local stale = vim.fn.bufnr("^" .. vim.fn.escape(name, "[]*?{}\\,") .. "$")
  if stale > 0 then
    pcall(vim.api.nvim_buf_delete, stale, { force = true })
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, util.lines((text:gsub("\n$", ""))))
  pcall(vim.api.nvim_buf_set_name, buf, name)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  util.highlight_as(buf, path)
  return buf
end

--- Red for the old side, green for the new one, derived from the colour scheme.
local function highlights()
  local function channel(name, key, fallback)
    return vim.api.nvim_get_hl(0, { name = name, link = false })[key] or fallback
  end
  local dark = vim.o.background == "dark"
  local base = channel("Normal", "bg", dark and 0x1e1e2e or 0xffffff)
  local function mix(color, amount)
    local out = 0
    for _, unit in ipairs({ 0x10000, 0x100, 1 }) do
      local a, b = math.floor(base / unit) % 256, math.floor(color / unit) % 256
      out = out + math.floor(a + (b - a) * amount + 0.5) * unit
    end
    return out
  end
  local red = channel("Removed", "fg", dark and 0xf38ba8 or 0xd20f39)
  local green = channel("Added", "fg", dark and 0xa6e3a1 or 0x40a02b)
  for name, color in pairs({ Old = red, New = green }) do
    vim.api.nvim_set_hl(0, "ClaudeDiff" .. name, { bg = mix(color, 0.2) })
    vim.api.nvim_set_hl(0, "ClaudeDiff" .. name .. "Text", { bg = mix(color, 0.45), bold = true })
  end
  vim.api.nvim_set_hl(0, "ClaudeDiffGap", { fg = mix(channel("Comment", "fg", 0x808080), 0.4) })
end

local function winhighlight(side)
  local line, text = "ClaudeDiff" .. side, "ClaudeDiff" .. side .. "Text"
  return ("DiffAdd:%s,DiffChange:%s,DiffText:%s,DiffDelete:ClaudeDiffGap"):format(line, line, text)
end

--- True when a changed line would be cut off at the window edge.
local function changes_overflow(old, new, hunks, width)
  local before, after = util.lines(old), util.lines(new)
  for _, h in ipairs(hunks) do
    for side, lines in pairs({ [1] = before, [3] = after }) do
      for i = h[side], h[side] + h[side + 1] - 1 do
        if vim.fn.strdisplaywidth(lines[i] or "") > width then
          return true
        end
      end
    end
  end
  return false
end

function M.is_open(req)
  return current ~= nil and (not req or current.req == req)
end

function M.close()
  local c = current
  if not c then
    return
  end
  current = nil
  if vim.api.nvim_tabpage_is_valid(c.tab) then
    pcall(vim.cmd.tabclose, vim.api.nvim_tabpage_get_number(c.tab))
  end
  if vim.api.nvim_win_is_valid(c.back) then
    vim.api.nvim_set_current_win(c.back)
    if c.insert then
      vim.cmd("startinsert!")
    end
  end
end

--- @param req table pending request, see approve.lua
--- @param decide fun(req:table, decision:"allow"|"always"|"deny")
function M.open(req, decide)
  M.close()
  local path = req.input.file_path
  local old, new, partial = M.texts(req.tool, req.input)
  local add, del = util.diff_stat(old, new)
  local hunks = vim.diff(old, new, { result_type = "indices" }) --[[@as integer[][] ]]
  local rel = util.relpath(path, req.cwd)

  local back, insert = vim.api.nvim_get_current_win(), vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
  vim.cmd.stopinsert()
  local left = scratch(old, "claude://current/" .. rel, path)
  local right = scratch(new, "claude://proposed/" .. rel, path)
  vim.cmd("tab sbuffer " .. left)
  local left_win = vim.api.nvim_get_current_win()
  -- the new window copies options of the one we came from, which may be the chat
  vim.wo[left_win].winfixbuf = false
  local right_win = vim.api.nvim_open_win(right, true, { split = "right", win = left_win })
  current = { req = req, tab = vim.api.nvim_get_current_tabpage(), back = back, insert = insert }

  highlights()
  vim.cmd("wincmd =")
  local wrap = changes_overflow(old, new, hunks, vim.api.nvim_win_get_width(left_win) - 7)
  local exists = vim.fn.filereadable(path) == 1
  local function key(lhs, text)
    return "%#Special#" .. lhs .. "%#Comment# " .. text .. "  "
  end
  local bars = {
    [left_win] = ("%%#Removed# %s%%#Comment#  -%d%%=%s "):format(
      exists and "BEFORE" or "NEW FILE",
      del,
      (rel:gsub("%%", "%%%%"))
    ),
    [right_win] = ("%%#Added# AFTER%%#Comment#  +%d%%="):format(add) .. (#hunks > 1 and key(
      "n/N",
      #hunks .. " changes"
    ) or "") .. key("a", "accept") .. key("r", "reject") .. key("A", "accept all") .. key("q", "later"),
  }
  for win, bar in pairs(bars) do
    vim.api.nvim_win_call(win, function()
      vim.cmd.diffthis()
    end)
    for k, v in pairs({
      number = true,
      relativenumber = false,
      wrap = wrap,
      linebreak = false,
      breakindent = true,
      signcolumn = "no",
      statuscolumn = "",
      conceallevel = 0,
      winfixwidth = false,
      winfixheight = false,
      -- no folding at all: folds of the two sides can differ and then hide the change
      foldmethod = "manual",
      foldenable = false,
      foldcolumn = "0",
      cursorline = false,
      colorcolumn = "",
      winhighlight = winhighlight(win == left_win and "Old" or "New"),
      winbar = bar,
    }) do
      vim.api.nvim_set_option_value(k, v, { win = win, scope = "local" })
    end
  end

  --- Moves to the next (1) or previous (-1) change, wrapping around, and centres it.
  local function jump(step)
    local side = vim.api.nvim_get_current_win() == left_win and 1 or 3
    local rows = {}
    for _, h in ipairs(hunks) do
      -- a hunk without lines on this side sits after its start line
      rows[#rows + 1] = math.max(1, h[side])
    end
    if #rows == 0 then
      return
    end
    local lnum, target = vim.fn.line("."), nil
    if step > 0 then
      for i = #rows, 1, -1 do
        target = rows[i] > lnum and rows[i] or target
      end
    else
      for _, row in ipairs(rows) do
        target = row < lnum and row or target
      end
    end
    target = target or (step > 0 and rows[1] or rows[#rows])
    vim.api.nvim_win_set_cursor(0, { math.min(target, vim.fn.line("$")), 0 })
    vim.cmd("normal! zz")
    vim.cmd.syncbind()
  end
  if #hunks > 0 then
    vim.api.nvim_win_set_cursor(right_win, { math.min(math.max(1, hunks[1][3]), vim.fn.line("$")), 0 })
    vim.cmd("normal! zz")
    vim.cmd.syncbind()
  end

  -- ignore keys that were typed before the diff appeared
  local opened = vim.uv.now()
  for _, buf in ipairs({ left, right }) do
    local function map(lhs, fn, desc)
      vim.keymap.set("n", lhs, function()
        vim.uv.update_time()
        if vim.uv.now() - opened > 400 then
          fn()
        end
      end, { buffer = buf, nowait = true, desc = desc })
    end
    -- stylua: ignore start
    map("a", function() decide(req, "allow") end, "Accept edit")
    map("A", function() decide(req, "always") end, "Accept all edits this session")
    map("r", function() decide(req, "deny") end, "Reject edit")
    map("q", M.close, "Decide later")
    map("n", function() jump(1) end, "Next change")
    map("N", function() jump(-1) end, "Previous change")
    map("?", util.show_keys, "Show keys")
    -- stylua: ignore end
  end

  if partial then
    util.warn("Could not find the text to replace in " .. rel .. ". Showing only the changed snippet.")
  end
  local file_buf = vim.fn.bufnr(vim.fn.fnameescape(path))
  if file_buf > 0 and vim.bo[file_buf].modified then
    util.warn(rel .. " has unsaved changes. Claude edits the file on disk, so save or discard them first.")
  end
end

return M
