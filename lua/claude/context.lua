-- Editor context. The prompt holds short tokens (@file, @file#L3-9, @diagnostics, @diff, @terminal);
-- the text behind them is attached when the prompt is sent.
local config = require("claude.config")
local util = require("claude.util")

local M = {
  selections = {}, ---@type table<string, {label:string, text:string}>
}

M.OPEN = "<editor-context"

local MAX_BYTES = 100000

local function clip(text)
  if #text > MAX_BYTES then
    return text:sub(1, MAX_BYTES) .. "\n[truncated]"
  end
  return text
end

function M.token(path)
  return path:find("%s") and ('@"%s"'):format(path) or "@" .. path
end

local function buf_path(buf, cwd)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or vim.bo[buf].buftype ~= "" then
    return nil
  end
  return util.relpath(name, cwd)
end

--- Lines of the visual selection, or the cursor line in normal mode.
function M.range()
  local a, b = vim.fn.line("."), vim.fn.line(".")
  if vim.api.nvim_get_mode().mode:match("^[vV\22]") then
    b = vim.fn.line("v")
  end
  return math.min(a, b), math.max(a, b)
end

---@return string? token
function M.selection(buf, first, last, cwd)
  local path = buf_path(buf, cwd) or "[unnamed]"
  local label = ("%s:%d-%d"):format(path, first, last)
  local tok = M.token(("%s#L%d-%d"):format(path, first, last))
  M.selections[tok] = {
    label = label,
    text = table.concat(vim.api.nvim_buf_get_lines(buf, first - 1, last, false), "\n"),
  }
  return tok
end

---@return string? token
function M.file(buf, cwd)
  local path = buf_path(buf, cwd)
  if not path then
    util.warn("This window does not show a file")
    return nil
  end
  return M.token(path)
end

local severity = { "error", "warning", "info", "hint" }

function M.format_diagnostics(items, cwd)
  local out = {}
  for _, d in ipairs(items) do
    local source = d.source and (" [" .. d.source .. (d.code and " " .. tostring(d.code) or "") .. "]") or ""
    out[#out + 1] = ("%s:%d:%d: %s: %s%s"):format(
      util.relpath(vim.api.nvim_buf_get_name(d.bufnr), cwd),
      d.lnum + 1,
      d.col + 1,
      severity[d.severity] or "?",
      d.message:gsub("\n", " "),
      source
    )
  end
  return table.concat(out, "\n")
end

local function diagnostics(cwd)
  local items = vim.diagnostic.get(nil, { severity = { min = vim.diagnostic.severity.WARN } })
  return #items > 0 and M.format_diagnostics(items, cwd) or "No errors or warnings in the open files."
end

local function git(cwd, ...)
  local res = vim.system({ "git", "-C", cwd, ... }, { text = true }):wait(5000)
  return res.code == 0 and res.stdout or nil
end

local function git_diff(cwd)
  if not git(cwd, "rev-parse", "--git-dir") then
    return nil, "This project is not a git repository"
  end
  -- a repository without commits has no HEAD
  local text = git(cwd, "diff", "HEAD") or git(cwd, "diff") or ""
  local untracked = git(cwd, "ls-files", "--others", "--exclude-standard") or ""
  if untracked ~= "" then
    text = text .. "\nUntracked files:\n" .. untracked
  end
  return text ~= "" and text or "No uncommitted changes."
end

local function terminal()
  local best, used
  for _, info in ipairs(vim.fn.getbufinfo()) do
    local is_claude = info.name:match(":[^:]*claude[^/]*$")
    if vim.bo[info.bufnr].buftype == "terminal" and not is_claude and (not used or info.lastused > used) then
      best, used = info.bufnr, info.lastused
    end
  end
  if not best then
    return nil, "No terminal is open"
  end
  local lines = vim.api.nvim_buf_get_lines(best, 0, -1, false)
  while lines[#lines] and vim.trim(lines[#lines]) == "" do
    lines[#lines] = nil
  end
  return table.concat(vim.list_slice(lines, math.max(1, #lines - config.values.terminal_lines + 1)), "\n")
end

M.special = {
  ["@diagnostics"] = { desc = "Errors and warnings of open files", source = "diagnostics", get = diagnostics },
  ["@diff"] = { desc = "Uncommitted git changes", source = "git diff", get = git_diff },
  ["@terminal"] = { desc = "Recent terminal output", source = "terminal output", get = terminal },
}

local function unsaved(path, cwd)
  local full = vim.startswith(path, "/") and path or vim.fs.joinpath(cwd, path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].modified and vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) == full then
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    end
  end
end

--- Builds the message for Claude from what was typed.
---@return string
function M.expand(prompt, cwd)
  local attached, seen = {}, {}
  local function attach(source, text)
    attached[#attached + 1] = ('%s source="%s">\n%s\n</editor-context>'):format(M.OPEN, source, clip(text))
  end

  local function resolve(tok)
    local sel, special = M.selections[tok], M.special[tok]
    if sel then
      if not seen[tok] then
        attach(sel.label, sel.text)
      end
      seen[tok] = true
      return sel.label -- not an @mention, or the CLI would attach the saved file as well
    elseif special then
      if not seen[tok] then
        local text, err = special.get(cwd)
        if text then
          attach(special.source, text)
        else
          util.warn(err)
          attach(special.source, "(unavailable: " .. err .. ")")
        end
      end
      seen[tok] = true
      return "the " .. special.source
    end
    local path = tok:gsub('^@"?', ""):gsub('"$', "")
    local text = unsaved(path, cwd)
    if text and not seen[tok] then
      seen[tok] = true
      attach(path .. " (unsaved editor buffer, newer than the file on disk)", text)
    end
    return tok
  end

  local text = (" " .. prompt)
    :gsub('(%s)(@"[^"\n]*")', function(space, tok)
      return space .. resolve(tok)
    end)
    :gsub('(%s)(@[^%s"]+)', function(space, tok)
      -- punctuation may follow directly: "fix @diagnostics."
      local bare, tail = tok:match("^(.-)([%.,;:!%?%)]*)$")
      return space .. resolve(bare) .. tail
    end)
    :sub(2)
  if #attached > 0 then
    text = text .. "\n\n" .. table.concat(attached, "\n")
  end
  return text
end

--- Removes what `expand` attached, for showing saved sessions.
function M.strip(text)
  local at = text:find("\n\n" .. M.OPEN, 1, true)
  return at and text:sub(1, at - 1) or text
end

return M
