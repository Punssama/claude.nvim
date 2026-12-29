-- How each Claude tool is described in the transcript.
local util = require("claude.util")

local M = {}

M.edit_tools = { Edit = true, MultiEdit = true, Write = true }

local function first_line(s)
  return (vim.trim(s or ""):gsub("\n.*", " …"))
end

function M.name(name)
  local server, tool = name:match("^mcp__(.-)__(.+)$")
  return server and (server .. ":" .. tool) or name
end

--- One-line argument summary.
function M.arg(name, input, cwd)
  input = input or {}
  if input.file_path or input.notebook_path then
    return util.relpath(input.file_path or input.notebook_path, cwd)
  elseif name == "Bash" then
    return first_line(input.command)
  elseif name == "Grep" or name == "Glob" then
    local where = input.path and ("  in " .. util.relpath(input.path, cwd)) or ""
    return '"' .. (input.pattern or "") .. '"' .. where
  elseif name == "TodoWrite" and input.todos then
    local done = 0
    for _, t in ipairs(input.todos) do
      done = done + (t.status == "completed" and 1 or 0)
    end
    return ("%d/%d done"):format(done, #input.todos)
  elseif name == "AskUserQuestion" and input.questions and input.questions[1] then
    return first_line(input.questions[1].question)
  elseif name == "ExitPlanMode" then
    return "plan ready"
  end
  for _, key in ipairs({ "description", "query", "url", "skill", "subject", "prompt" }) do
    if type(input[key]) == "string" then
      return first_line(input[key])
    end
  end
  for _, v in vim.spairs(input) do
    if type(v) == "string" then
      return first_line(v)
    end
  end
  return ""
end

--- tool_result content is a string or a list of content parts.
function M.result_text(content)
  if type(content) == "string" then
    return content
  end
  local out = {}
  for _, part in ipairs(type(content) == "table" and content or {}) do
    out[#out + 1] = part.type == "text" and part.text or ("[" .. tostring(part.type) .. "]")
  end
  return table.concat(out, "\n")
end

local function patch_of(block)
  local r = block.result
  return type(r) == "table" and type(r.structuredPatch) == "table" and r.structuredPatch or nil
end

--- Short outcome shown after the argument, e.g. "+3 -1".
function M.summary(block)
  if block.state == "denied" then
    return "rejected"
  elseif block.state == "stopped" then
    return "stopped"
  elseif block.state == "error" then
    return first_line((block.output or "failed"):gsub("</?tool_use_error>", ""))
  elseif block.state ~= "ok" then
    return block.sub and ("↳ " .. block.sub) or ""
  end
  local r = type(block.result) == "table" and block.result or {}
  local patch = patch_of(block)
  if patch then
    if #patch == 0 and block.input and block.input.content then
      return ("new file, %d lines"):format(#util.lines((block.input.content:gsub("\n$", ""))))
    end
    local add, del = 0, 0
    for _, hunk in ipairs(patch) do
      for _, line in ipairs(hunk.lines) do
        local c = line:sub(1, 1)
        add, del = add + (c == "+" and 1 or 0), del + (c == "-" and 1 or 0)
      end
    end
    return ("+%d -%d"):format(add, del)
  elseif type(r.file) == "table" and r.file.numLines then
    return r.file.numLines .. " lines"
  elseif type(r.numFiles) == "number" then
    return r.numFiles .. " files"
  end
  if block.name == "AskUserQuestion" and type(r.answers) == "table" then
    return "→ " .. table.concat(vim.tbl_values(r.answers), " · ")
  end
  local text = vim.trim(block.output or "")
  if text == "" then
    return "no output"
  end
  local n = #util.lines(text)
  return n == 1 and "1 line" or (n .. " lines")
end

--- Body of an expanded tool call: list of { text, highlight? }.
function M.details(block, max)
  local out = {}
  local function add(text, hl)
    for _, line in ipairs(util.lines(text)) do
      out[#out + 1] = { line, hl }
    end
  end
  local input, name = block.input or {}, block.name
  local patch = patch_of(block)

  if name == "Bash" then
    add("$ " .. (input.command or ""), "ClaudeToolName")
  elseif patch and #patch > 0 then
    for i, hunk in ipairs(patch) do
      if i > 1 then
        add("⋯", "ClaudeDim")
      end
      for _, line in ipairs(hunk.lines) do
        local c = line:sub(1, 1)
        add(line, c == "+" and "ClaudeAdd" or c == "-" and "ClaudeDelete" or "ClaudeDim")
      end
    end
  elseif M.edit_tools[name] then
    for _, e in ipairs(input.edits or { input }) do
      if e.old_string and e.old_string ~= "" then
        add("-" .. e.old_string:gsub("\n", "\n-"), "ClaudeDelete")
      end
      local new = e.new_string or e.content
      if new then
        add("+" .. new:gsub("\n", "\n+"), "ClaudeAdd")
      end
    end
  elseif name == "TodoWrite" then
    for _, t in ipairs(input.todos or {}) do
      local mark = t.status == "completed" and "✓ " or t.status == "in_progress" and "▶ " or "○ "
      add(mark .. (t.content or ""), t.status == "completed" and "ClaudeDim" or nil)
    end
  elseif name == "AskUserQuestion" then
    for _, q in ipairs(input.questions or {}) do
      add(q.question or "")
      for _, o in ipairs(q.options or {}) do
        add("  • " .. (o.label or ""), "ClaudeDim")
      end
    end
  elseif name ~= "ExitPlanMode" then
    for k, v in vim.spairs(input) do
      add(k .. ": " .. (type(v) == "string" and v or vim.json.encode(v)), "ClaudeDim")
    end
  end

  local quiet = M.edit_tools[name] and block.state == "ok" or name == "TodoWrite"
  if block.output and vim.trim(block.output) ~= "" and not quiet then
    add((block.output:gsub("\n+$", "")), block.state == "error" and "ClaudeError" or "ClaudeOutput")
  end
  if #out > max then
    local extra = #out - max
    out = vim.list_slice(out, 1, max)
    out[#out + 1] = { ("… %d more lines"):format(extra), "ClaudeDim" }
  end
  return out
end

return M
