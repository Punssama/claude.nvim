-- Saved conversations of the current project, read from Claude Code's own session files.
local context = require("claude.context")
local tools = require("claude.tools")
local util = require("claude.util")

local M = {}

local MAX_BLOCKS = 200
local CHUNK = 64 * 1024

local function dir()
  local root = vim.env.CLAUDE_CONFIG_DIR or vim.fn.expand("~/.claude")
  return root .. "/projects/" .. (vim.fn.getcwd():gsub("[^%w]", "-"))
end

local function decode(line)
  local ok, m = pcall(vim.json.decode, line, { luanil = { object = true } })
  return ok and type(m) == "table" and m or nil
end

--- What the user typed in an entry, or nil for tool results and injected text.
local function typed(m)
  if m.type ~= "user" or m.isMeta or m.isSidechain or m.isCompactSummary or not m.message then
    return nil
  end
  local c = m.message.content
  if type(c) == "table" then
    local parts = {}
    for _, p in ipairs(c) do
      if p.type == "text" then
        parts[#parts + 1] = p.text
      end
    end
    c = table.concat(parts, "\n")
  end
  if type(c) ~= "string" then
    return nil
  end
  local cmd = c:match("<command%-name>(.-)</command%-name>")
  if cmd then
    return vim.trim(cmd .. " " .. (c:match("<command%-args>(.-)</command%-args>") or ""))
  end
  if c:match("^<local%-command") or c:match("^%[Request interrupted") then
    return nil
  end
  c = vim.trim(context.strip(c:gsub("<system%-reminder>.-</system%-reminder>", "")))
  return c ~= "" and c or nil
end

--- Title without reading the whole file: titles repeat near its end, the first prompt is at its start.
local function title(path, size)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local head = f:read(CHUNK) or ""
  local tail = head
  if size > CHUNK then
    f:seek("set", size - CHUNK)
    tail = f:read(CHUNK) or ""
  end
  f:close()

  local found, custom
  for _, text in ipairs({ head, tail }) do
    for line in text:gmatch("[^\n]+") do
      if line:find('Title":"', 1, true) and #line < 2000 then
        local m = decode(line)
        if m and m.type == "custom-title" then
          custom = m.customTitle or custom
        elseif m and m.type == "ai-title" then
          found = m.aiTitle or found
        end
      end
    end
  end
  local first
  for line in head:gmatch("[^\n]+") do
    local m = line:find('"type":"user"', 1, true) and decode(line)
    first = m and typed(m)
    if first then
      break
    end
  end
  -- nothing was ever asked in this session
  if not first and not found and not custom then
    return nil
  end
  return ((custom or found or first):gsub("%s+", " ")), first
end

function M.list()
  local out, base = {}, dir()
  for name, kind in vim.fs.dir(base) do
    local id = kind == "file" and name:match("^(.*)%.jsonl$")
    local stat = id and vim.uv.fs_stat(base .. "/" .. name)
    if stat then
      out[#out + 1] = { id = id, path = base .. "/" .. name, mtime = stat.mtime.sec, size = stat.size }
    end
  end
  table.sort(out, function(a, b)
    return a.mtime > b.mtime
  end)
  local listed = {}
  for i = 1, math.min(#out, 100) do
    out[i].title, out[i].first = title(out[i].path, out[i].size)
    if out[i].title then
      listed[#listed + 1] = out[i]
    end
  end
  return listed
end

--- Transcript blocks of a saved session.
function M.load(path)
  local blocks, by_tool = {}, {}
  for line in io.lines(path) do
    local kind = line:find('"type":"user"', 1, true) or line:find('"type":"assistant"', 1, true)
    local m = kind and decode(line)
    if m and not m.isSidechain and m.message then
      local text = typed(m)
      if text then
        blocks[#blocks + 1] = { kind = "user", text = text }
      end
      for _, c in ipairs(type(m.message.content) == "table" and m.message.content or {}) do
        if m.type == "assistant" and c.type == "text" and vim.trim(c.text) ~= "" then
          blocks[#blocks + 1] = { kind = "text", text = vim.trim(c.text) }
        elseif c.type == "tool_use" then
          local b = { kind = "tool", name = c.name, input = c.input, state = "stopped" }
          by_tool[c.id] = b
          blocks[#blocks + 1] = b
        elseif c.type == "tool_result" and by_tool[c.tool_use_id] then
          local b = by_tool[c.tool_use_id]
          b.state = c.is_error and "error" or "ok"
          b.output, b.result = tools.result_text(c.content), m.toolUseResult
        end
      end
    end
  end
  if #blocks > MAX_BLOCKS then
    local hidden = #blocks - MAX_BLOCKS
    blocks = vim.list_slice(blocks, hidden + 1)
    table.insert(blocks, 1, { kind = "info", text = hidden .. " earlier messages are not shown" })
  end
  return blocks
end

local function ago(t)
  local s = os.time() - t
  if s < 3600 then
    return math.floor(s / 60) .. "m ago"
  elseif s < 86400 then
    return math.floor(s / 3600) .. "h ago"
  end
  return math.floor(s / 86400) .. "d ago"
end

function M.pick()
  local list = M.list()
  if #list == 0 then
    return util.notify("No saved conversations for this project")
  end
  util.select(list, {
    prompt = "Claude conversations",
    format_item = function(s)
      return ("%-8s %s"):format(ago(s.mtime), util.truncate(s.title, 90))
    end,
  }, function(s)
    require("claude").open()
    require("claude.chat").new({ id = s.id, blocks = M.load(s.path) })
    require("claude.ui").focus_input()
  end)
end

return M
