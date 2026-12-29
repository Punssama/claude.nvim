-- Rewrites selected lines in place: ask, preview as an inline diff, then accept or reject.
local config = require("claude.config")
local util = require("claude.util")

local M = {}

local ns = vim.api.nvim_create_namespace("claude_inline")
local active ---@type table?

local SYSTEM = [[You rewrite code inside an editor. You receive a file, the selected lines and an instruction.
Reply with the replacement for the selected lines only, inside <replacement> tags, with no explanation and no code fences.
Keep the original indentation and leave everything the instruction does not concern unchanged.
To delete the lines, reply with empty tags.]]

local CONTEXT_LINES = 400

local function range(job)
  local mark = vim.api.nvim_buf_get_extmark_by_id(job.buf, ns, job.mark, { details = true })
  return mark[1], mark[3] and mark[3].end_row
end

local function clear(job)
  if active == job then
    active = nil
  end
  if job.timer then
    job.timer:stop()
    job.timer:close()
    job.timer = nil
  end
  if job.proc then
    job.proc:kill(15)
    job.proc = nil
  end
  if vim.api.nvim_buf_is_valid(job.buf) then
    vim.api.nvim_buf_clear_namespace(job.buf, ns, 0, -1)
    if job.mapped then
      for _, lhs in ipairs({ "<CR>", "<BS>" }) do
        pcall(vim.keymap.del, "n", lhs, { buffer = job.buf })
      end
      for _, old in ipairs(job.saved_maps) do
        vim.api.nvim_buf_call(job.buf, function()
          vim.fn.mapset("n", false, old)
        end)
      end
    end
  end
end

local function hint(job, chunks)
  local first = range(job)
  job.hint = vim.api.nvim_buf_set_extmark(job.buf, ns, first, 0, {
    id = job.hint,
    virt_text = chunks,
    virt_text_pos = "eol",
    hl_mode = "combine",
  })
end

local function preview(job)
  local first = range(job)
  local old, new = table.concat(job.lines, "\n") .. "\n", table.concat(job.new, "\n") .. (#job.new > 0 and "\n" or "")
  local hunks = vim.diff(old, new, { result_type = "indices", algorithm = "histogram" }) --[[@as integer[][] ]]
  for _, h in ipairs(hunks) do
    local old_start, old_count, new_start, new_count = unpack(h)
    for i = 0, old_count - 1 do
      vim.api.nvim_buf_set_extmark(job.buf, ns, first + old_start - 1 + i, 0, { line_hl_group = "ClaudeDelete" })
    end
    if new_count > 0 then
      local virt = {}
      for i = new_start, new_start + new_count - 1 do
        local text = job.new[i]:gsub("\t", (" "):rep(vim.bo[job.buf].tabstop))
        local pad = math.max(0, vim.o.columns - vim.fn.strdisplaywidth(text))
        virt[#virt + 1] = { { text .. (" "):rep(pad), "ClaudeAdd" } }
      end
      -- with nothing removed, old_start is the line after which the text is inserted (0 = before all)
      local above = old_count == 0 and old_start == 0
      local row = above and first or first + old_start - 1 + math.max(old_count - 1, 0)
      vim.api.nvim_buf_set_extmark(job.buf, ns, row, 0, { virt_lines = virt, virt_lines_above = above })
    end
  end
  hint(
    job,
    { { "  ⏎", "ClaudeKey" }, { " accept  ", "ClaudeDim" }, { "⌫", "ClaudeKey" }, { " reject", "ClaudeDim" } }
  )

  job.ready, job.mapped, job.saved_maps = true, true, {}
  vim.api.nvim_buf_call(job.buf, function()
    for _, lhs in ipairs({ "<CR>", "<BS>" }) do
      local old_map = vim.fn.maparg(lhs, "n", false, true)
      if old_map.buffer == 1 then
        table.insert(job.saved_maps, old_map)
      end
    end
  end)
  vim.keymap.set("n", "<CR>", M.accept, { buffer = job.buf, desc = "Accept Claude rewrite" })
  vim.keymap.set("n", "<BS>", M.reject, { buffer = job.buf, desc = "Reject Claude rewrite" })
end

function M.active()
  return active ~= nil
end

function M.accept()
  local job = active
  if not job or not job.ready then
    return
  end
  local first, last = range(job)
  local now = vim.api.nvim_buf_get_lines(job.buf, first, last, false)
  if not vim.deep_equal(now, job.lines) then
    clear(job)
    return util.warn("The lines changed since the rewrite was requested, so it was not applied")
  end
  clear(job)
  vim.api.nvim_buf_set_lines(job.buf, first, last, false, job.new)
end

function M.reject()
  if active then
    clear(active)
  end
end

local function build_prompt(job, instruction)
  local buf, first, last = job.buf, job.first, job.last
  local count = vim.api.nvim_buf_line_count(buf)
  local from, to = math.max(1, first - CONTEXT_LINES), math.min(count, last + CONTEXT_LINES)
  local before = vim.api.nvim_buf_get_lines(buf, from - 1, first - 1, false)
  local after = vim.api.nvim_buf_get_lines(buf, last, to, false)
  local parts = {
    ("File: %s (%s)"):format(util.relpath(vim.api.nvim_buf_get_name(buf)), vim.bo[buf].filetype),
    "<before>\n" .. table.concat(before, "\n") .. "\n</before>",
    "<selected>\n" .. table.concat(job.lines, "\n") .. "\n</selected>",
    "<after>\n" .. table.concat(after, "\n") .. "\n</after>",
  }
  local diags = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    if d.lnum >= first - 1 and d.lnum < last then
      diags[#diags + 1] = d
    end
  end
  if #diags > 0 then
    parts[#parts + 1] = "<diagnostics>\n" .. require("claude.context").format_diagnostics(diags) .. "\n</diagnostics>"
  end
  parts[#parts + 1] = "Instruction: " .. instruction
  return table.concat(parts, "\n\n")
end

local function finish(job, res)
  job.proc = nil
  if active ~= job or not vim.api.nvim_buf_is_valid(job.buf) then
    return
  end
  local ok, out = pcall(vim.json.decode, res.stdout or "")
  local text = ok and type(out) == "table" and out.result
  if type(text) ~= "string" or (ok and out.is_error) then
    clear(job)
    return util.warn("Rewrite failed: " .. (type(text) == "string" and text or vim.trim(res.stderr or "")))
  end
  local body = text:match("<replacement>\n?(.*)</replacement>")
  if not body then
    clear(job)
    return util.warn("Claude did not return a rewrite: " .. util.truncate(vim.trim(text), 200))
  end
  body = body:gsub("\n[ \t]*$", "")
  job.new = body == "" and {} or util.lines(body)
  if job.timer then
    job.timer:stop()
    job.timer:close()
    job.timer = nil
  end
  if vim.deep_equal(job.new, job.lines) then
    clear(job)
    return util.notify("Claude suggests no change")
  end
  preview(job)
end

local function run(job, instruction)
  job.mark =
    vim.api.nvim_buf_set_extmark(job.buf, ns, job.first - 1, 0, { end_row = job.last, end_col = 0, strict = false })
  local frames, i = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }, 0
  job.timer = assert(vim.uv.new_timer())
  job.timer:start(
    0,
    100,
    vim.schedule_wrap(function()
      if active == job and job.timer and vim.api.nvim_buf_is_valid(job.buf) then
        i = i % #frames + 1
        hint(job, { { "  " .. frames[i] .. " Claude is rewriting…", "ClaudeKey" } })
      end
    end)
  )
  -- stylua: ignore
  local cmd = {
    config.values.cmd, "-p",
    "--output-format", "json",
    "--model", config.values.inline_model,
    "--tools", "",
    "--strict-mcp-config",
    "--disable-slash-commands",
    "--no-session-persistence",
    "--system-prompt", SYSTEM,
  }
  local ok, proc = pcall(
    vim.system,
    cmd,
    {
      text = true,
      stdin = build_prompt(job, instruction),
      env = config.env(),
      clear_env = true,
    },
    vim.schedule_wrap(function(res)
      finish(job, res)
    end)
  )
  if not ok then
    clear(job)
    return util.warn("Could not start Claude Code: " .. tostring(proc))
  end
  job.proc = proc
end

--- Asks for an instruction and rewrites lines first..last (1-based) of the current buffer.
function M.start(first, last)
  local buf = vim.api.nvim_get_current_buf()
  if not vim.bo[buf].modifiable or vim.bo[buf].buftype ~= "" then
    return util.warn("This buffer cannot be edited")
  end
  vim.ui.input({ prompt = ("Rewrite lines %d-%d: "):format(first, last) }, function(instruction)
    if not instruction or vim.trim(instruction) == "" then
      return
    end
    M.reject()
    active = { buf = buf, first = first, last = last, lines = vim.api.nvim_buf_get_lines(buf, first - 1, last, false) }
    run(active, instruction)
  end)
end

return M
