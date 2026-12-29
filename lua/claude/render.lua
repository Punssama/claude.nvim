-- Draws transcript blocks into the chat buffer. Only the block that changed is rewritten.
--
-- Blocks: { kind = "user"|"text"|"plan"|"tool"|"info"|"error", ... }
-- Only "text" and "plan" blocks are parsed as markdown. Each is its own treesitter region, so file
-- names such as __init__.py are left alone and an unclosed code fence cannot leak into later blocks.
local config = require("claude.config")
local tools = require("claude.tools")
local util = require("claude.util")

local M = {}

local ns = vim.api.nvim_create_namespace("claude_chat")

function M.highlights()
  local links = {
    ClaudeUser = "Function",
    ClaudeAssistant = "Keyword",
    ClaudeUserText = "Normal",
    ClaudeToolName = "Type",
    ClaudeToolArg = "Normal",
    ClaudeDim = "Comment",
    ClaudeOutput = "Comment",
    ClaudeError = "DiagnosticError",
    ClaudePending = "DiagnosticWarn",
    ClaudeKey = "Special",
    ClaudeAdd = "DiffAdd",
    ClaudeDelete = "DiffDelete",
    ClaudeCode = "ColorColumn",
    ClaudeMention = "Special",
  }
  for name, link in pairs(links) do
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
  end
end

---@param view {buf:integer, blocks:table[], width:fun():integer, cwd:string}
local function build(view, block, prev)
  local lines, marks, md = {}, {}, nil
  local function put(text, hl)
    lines[#lines + 1] = text
    if hl and text ~= "" then
      marks[#marks + 1] = { #lines - 1, 0, { end_col = #text, hl_group = hl } }
    end
  end
  local function put_chunks(chunks)
    local text, col = {}, 0
    for _, c in ipairs(chunks) do
      local s = c[1]:gsub("\n", " ")
      if c[2] and s ~= "" then
        marks[#marks + 1] = { #lines, col, { end_col = col + #s, hl_group = c[2] } }
      end
      text[#text + 1], col = s, col + #s
    end
    lines[#lines + 1] = table.concat(text)
  end

  local kind = block.kind
  if prev and not (kind == "tool" and prev.kind == "tool") then
    put("")
  end
  local by_claude = kind == "text" or kind == "tool" or kind == "plan"
  if by_claude and (not prev or prev.kind == "user" or prev.kind == "info" or prev.kind == "error") then
    put("Claude", "ClaudeAssistant")
  end

  if kind == "user" then
    put("You", "ClaudeUser")
    for _, l in ipairs(util.lines(block.text)) do
      put(l, "ClaudeUserText")
    end
  elseif kind == "info" or kind == "error" then
    for _, l in ipairs(util.lines(block.text)) do
      put(l, kind == "info" and "ClaudeDim" or "ClaudeError")
    end
  elseif kind == "text" or kind == "plan" then
    if kind == "plan" then
      put("Plan", "ClaudePending")
    end
    local first = #lines
    local fence
    for _, l in ipairs(util.lines(block.text)) do
      put(l)
      local mark = l:match("^%s*(```+)") or l:match("^%s*(~~~+)")
      local in_code = fence ~= nil
      if mark then
        if not fence then
          fence, in_code = mark, true
        elseif mark:sub(1, #fence) == fence then
          fence = nil
        end
      end
      if in_code then
        marks[#marks + 1] = { #lines - 1, 0, { line_hl_group = "ClaudeCode" } }
      end
    end
    md = { first, #lines }
  elseif kind == "tool" then
    local waiting = block.pending ~= nil
    local open = block.expanded or waiting
    local icon = waiting and "?"
      or block.state == "error" and "✗"
      or block.state == "denied" and "✗"
      or open and "▾"
      or "▸"
    local bad = block.state == "error" or block.state == "denied"
    local name = tools.name(block.name)
    local summary = tools.summary(block)
    local room = view.width() - vim.fn.strdisplaywidth(name) - 5
    summary = util.truncate(summary, math.max(12, math.floor(room * 0.5)))
    local arg = util.truncate(
      tools.arg(block.name, block.input, view.cwd),
      math.max(8, room - vim.fn.strdisplaywidth(summary) - 2)
    )
    put_chunks({
      { icon .. " ", waiting and "ClaudePending" or bad and "ClaudeError" or "ClaudeDim" },
      { name, "ClaudeToolName" },
      { arg ~= "" and " " .. arg or "", "ClaudeToolArg" },
      { summary ~= "" and "  " .. summary or "", bad and "ClaudeError" or "ClaudeDim" },
    })
    if open then
      for _, d in ipairs(tools.details(block, config.values.max_output_lines)) do
        put_chunks({ { "  " }, { d[1], d[2] } })
      end
    end
    if waiting then
      local chunks = { { "  " } }
      for _, k in ipairs(block.pending.keys) do
        chunks[#chunks + 1] = { k[1], "ClaudeKey" }
        chunks[#chunks + 1] = { " " .. k[2] .. "   ", "ClaudeDim" }
      end
      put_chunks(chunks)
    end
  end
  return lines, marks, md
end

local function set_regions(view)
  local regions, row = {}, 0
  for _, b in ipairs(view.blocks) do
    if b.md and b.n and b.md[2] > b.md[1] then
      regions[#regions + 1] = { { row + b.md[1], 0, row + b.md[2], 0 } }
    end
    row = row + (b.n or 0)
  end
  if #regions == 0 then
    if view.highlighting then
      vim.treesitter.stop(view.buf)
      view.highlighting = false
    end
    return
  end
  local ok, parser = pcall(vim.treesitter.get_parser, view.buf, "markdown")
  if not ok or not parser then
    return
  end
  parser:set_included_regions(regions)
  if not view.highlighting then
    view.highlighting = pcall(vim.treesitter.start, view.buf, "markdown")
  end
end

local function draw(view, index)
  local buf, block = view.buf, view.blocks[index]
  local start = 0
  for i = 1, index - 1 do
    start = start + view.blocks[i].n
  end
  local old_n = block.n or 0
  local lines, marks, md = build(view, block, view.blocks[index - 1])

  vim.bo[buf].modifiable = true
  if index == 1 and not block.n then
    -- the buffer still holds the single empty line of a new buffer
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  else
    vim.api.nvim_buf_clear_namespace(buf, ns, start, start + old_n)
    -- keep the unchanged head: while streaming only the tail of the text differs
    local current = vim.api.nvim_buf_get_lines(buf, start, start + old_n, false)
    local same = 0
    while same < #current and same < #lines and current[same + 1] == lines[same + 1] do
      same = same + 1
    end
    if same < #current or same < #lines then
      vim.api.nvim_buf_set_lines(buf, start + same, start + old_n, false, vim.list_slice(lines, same + 1))
    end
  end
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false

  for _, m in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, start + m[1], m[2], m[3])
  end
  block.n, block.md = #lines, md
end

--- Rewrites the given blocks (all when `indices` is nil).
function M.update(view, indices)
  if not vim.api.nvim_buf_is_valid(view.buf) then
    return
  end
  if indices then
    table.sort(indices)
    for _, i in ipairs(indices) do
      draw(view, i)
    end
  else
    vim.bo[view.buf].modifiable = true
    vim.api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
    vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, {})
    vim.bo[view.buf].modifiable = false
    for i, b in ipairs(view.blocks) do
      b.n = nil
      draw(view, i)
    end
  end
  set_regions(view)
end

--- Block under a 1-based buffer line.
function M.block_at(view, lnum)
  local row = 0
  for i, b in ipairs(view.blocks) do
    row = row + (b.n or 0)
    if lnum <= row then
      return b, i
    end
  end
end

return M
