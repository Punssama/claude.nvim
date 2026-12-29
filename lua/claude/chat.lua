-- The conversation: turns CLI messages into transcript blocks and prompts into CLI messages.
local Client = require("claude.client")
local approve = require("claude.approve")
local config = require("claude.config")
local context = require("claude.context")
local render = require("claude.render")
local tools = require("claude.tools")
local ui = require("claude.ui")
local util = require("claude.util")

local M = {
  client = nil, ---@type claude.Client?
  session_id = nil, ---@type string?
  cwd = nil, ---@type string?
  busy = false,
  status = {}, -- model, mode, percent, cost, limit
  commands = {}, -- slash commands reported by the CLI
  models = {},
  history = {}, -- prompts typed in this Neovim session
}

local view = { blocks = {}, buf = nil, width = ui.chat_width }
local by_tool = {} ---@type table<string, table>
local streamed = {} ---@type table<string, boolean> message ids whose text arrived as a stream
local current = {} ---@type table<integer, table> stream index -> text block
local dirty = {} ---@type table<table, boolean>
local flush_timer = assert(vim.uv.new_timer())
local spin_timer = assert(vim.uv.new_timer())
local flush_scheduled = false
local activity, started

M.modes = {
  { id = "default", label = "ask", desc = "Ask before every edit and command" },
  { id = "acceptEdits", label = "auto-edit", desc = "Edit files without asking, ask for other actions" },
  { id = "plan", label = "plan", desc = "Read and plan only, change nothing" },
  { id = "auto", label = "auto", desc = "Claude Code decides what is safe to run without asking" },
}

-- Transcript -----------------------------------------------------------------

local function flush()
  flush_scheduled = false
  if not view.buf or not next(dirty) then
    return
  end
  local indices = {}
  for i, b in ipairs(view.blocks) do
    if dirty[b] then
      indices[#indices + 1] = i
    end
  end
  dirty = {}
  local follow = ui.should_follow()
  render.update(view, indices)
  if follow then
    ui.scroll_to_end()
  end
end

function M.touch(block)
  dirty[block] = true
  if not flush_scheduled then
    flush_scheduled = true
    flush_timer:start(40, 0, vim.schedule_wrap(flush))
  end
end

--- Appends a block, or inserts it before another one.
function M.add(block, before)
  local at = #view.blocks + 1
  for i, b in ipairs(view.blocks) do
    if b == before then
      at = i
      dirty[b] = true
    end
  end
  table.insert(view.blocks, at, block)
  M.touch(block)
  return block
end

--- The block of a tool call, created on first sight.
function M.tool_block(id, name, input)
  local block = id and by_tool[id]
  if not block then
    block = { kind = "tool", name = name, state = "running" }
    by_tool[id or {}] = block
    M.add(block)
  end
  if input then
    block.input = input
  end
  M.touch(block)
  return block
end

local function reset_transcript(blocks)
  view.blocks = blocks or {}
  by_tool, streamed, current, dirty = {}, {}, {}, {}
  if view.buf then
    render.update(view)
    ui.scroll_to_end()
  end
end

-- Status ---------------------------------------------------------------------

local frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

function M.refresh_status()
  local s, parts = M.status, {}
  local function put(text, hl)
    parts[#parts + 1] = { text, hl or "ClaudeDim" }
  end
  if #approve.queue > 0 then
    put(("%d waiting for you"):format(#approve.queue), "ClaudePending")
  elseif M.busy then
    local frame = frames[math.floor(vim.uv.now() / 100) % #frames + 1]
    local secs = started and math.floor((vim.uv.now() - started) / 1000) or 0
    put(("%s %s %ds"):format(frame, activity or "Working", secs), "ClaudeKey")
  end
  if s.model then
    put((s.model:gsub("^claude%-", ""):gsub("%[.*$", "")))
  end
  for _, m in ipairs(M.modes) do
    if m.id == (s.mode or "default") then
      put(m.label, m.id ~= "default" and "ClaudePending" or nil)
    end
  end
  if s.percent then
    put(s.percent .. "% ctx", s.percent >= 80 and "ClaudePending" or nil)
  end
  if s.cost and s.cost > 0 then
    put(("$%.2f"):format(s.cost))
  end
  if s.limit then
    put(("5h %d%%"):format(s.limit), s.limit >= 80 and "ClaudePending" or nil)
  end

  -- the most important parts come first; drop what does not fit
  local out, room = {}, ui.chat_width() - 3
  for i, p in ipairs(parts) do
    room = room - vim.fn.strdisplaywidth(p[1]) - 3
    if room < 0 and i > 1 then
      break
    end
    out[#out + 1] = { i == 1 and " " or "· ", "ClaudeDim" }
    out[#out + 1] = { p[1] .. " ", p[2] }
  end
  local title = " Ask Claude "
  if #approve.queue > 0 then
    title = { { " Type a to accept, r to reject ", "ClaudePending" } }
  end
  ui.set_border(title, out)
end

local function set_busy(busy)
  if busy == M.busy then
    return
  end
  M.busy = busy
  if busy then
    started, activity = vim.uv.now(), nil
    spin_timer:start(
      100,
      100,
      vim.schedule_wrap(function()
        if M.busy then
          M.refresh_status()
        end
      end)
    )
  else
    spin_timer:stop()
  end
  M.refresh_status()
end

local function refresh_context()
  if not M.client then
    return
  end
  M.client:request({ subtype = "get_context_usage" }, function(res)
    if res and res.percentage then
      M.status.percent = math.floor(res.percentage + 0.5)
      M.refresh_status()
    end
  end)
end

-- CLI messages ---------------------------------------------------------------

local function on_stream(event)
  local kind = event.type
  if kind == "message_start" then
    streamed[event.message.id] = true
    current = {}
    M.status.model = event.message.model or M.status.model
    set_busy(true)
  elseif kind == "content_block_start" then
    local c = event.content_block
    if c.type == "text" then
      activity = "Writing"
      current[event.index] = { kind = "text", text = c.text or "" }
    elseif c.type == "tool_use" then
      activity = "Preparing " .. tools.name(c.name)
      M.tool_block(c.id, c.name)
    elseif c.type == "thinking" then
      activity = "Thinking"
    end
  elseif kind == "content_block_delta" and event.delta.type == "text_delta" then
    local block = current[event.index]
    if block then
      block.text = block.text .. event.delta.text
      -- leading blank lines would leave a gap under the header
      if not block.added then
        block.text = block.text:gsub("^%s*\n", "")
        if vim.trim(block.text) ~= "" then
          block.added = true
          M.add(block)
        end
      else
        M.touch(block)
      end
    end
  elseif kind == "content_block_stop" then
    local block = current[event.index]
    if block and block.added then
      block.text = block.text:gsub("%s+$", "")
      M.touch(block)
    end
  end
end

local function on_assistant(message)
  for _, c in ipairs(message.content or {}) do
    if c.type == "tool_use" then
      M.tool_block(c.id, c.name, c.input)
      activity = "Running " .. tools.name(c.name)
    elseif c.type == "text" and not streamed[message.id] and vim.trim(c.text) ~= "" then
      -- output of slash commands and errors is not streamed
      M.add({ kind = "text", text = vim.trim(c.text) })
    end
  end
end

local function on_user(m)
  local content = m.message.content
  if type(content) == "string" then
    local out = content:match("^<local%-command%-stdout>(.-)</local%-command%-stdout>")
    local err = content:match("^<local%-command%-stderr>(.-)</local%-command%-stderr>")
    if out and vim.trim(out) ~= "" then
      M.add({ kind = "info", text = vim.trim(out:gsub("\27%[[%d;]*m", "")) })
    elseif err and vim.trim(err) ~= "" then
      M.add({ kind = "error", text = vim.trim(err) })
    end
    return
  end
  local edited = false
  for _, c in ipairs(content or {}) do
    local block = c.type == "tool_result" and by_tool[c.tool_use_id]
    if block then
      if block.state ~= "denied" then
        block.state = c.is_error and "error" or "ok"
      end
      block.output = tools.result_text(c.content)
      block.result, block.sub = m.tool_use_result, nil
      edited = edited or block.name ~= "Read"
      M.touch(block)
    end
  end
  if edited then
    vim.cmd("silent! checktime")
  end
  activity = "Working"
end

local function on_result(m)
  for _, block in pairs(by_tool) do
    if block.state == "running" then
      block.state = "stopped"
      M.touch(block)
    end
  end
  approve.cancel()
  if (m.terminal_reason or ""):find("^aborted") then
    M.add({ kind = "info", text = "Stopped" })
  elseif m.is_error then
    local text = m.result or table.concat(m.errors or {}, "\n")
    local last = view.blocks[#view.blocks]
    -- API errors also arrive as assistant text
    if not (last and last.text == vim.trim(text)) then
      M.add({ kind = "error", text = text ~= "" and text or ("Failed: " .. (m.subtype or "unknown error")) })
    end
  end
  M.status.cost = m.total_cost_usd or M.status.cost
  set_busy(false)
  refresh_context()
  if not ui.is_open() then
    util.notify("Claude has finished")
  end
end

local function on_message(m)
  local kind = m.type
  local parent = m.parent_tool_use_id
  if kind == "stream_event" then
    if not parent then
      on_stream(m.event)
    end
  elseif kind == "assistant" then
    if not parent then
      on_assistant(m.message)
    elseif by_tool[parent] then
      -- a subagent: show only its latest step on the parent line
      for _, c in ipairs(m.message.content or {}) do
        if c.type == "tool_use" then
          by_tool[parent].sub = c.name .. " " .. tools.arg(c.name, c.input, M.cwd)
          M.touch(by_tool[parent])
        end
      end
    end
  elseif kind == "user" then
    if not parent then
      on_user(m)
    end
  elseif kind == "result" then
    on_result(m)
  elseif kind == "control_request" then
    if m.request.subtype == "can_use_tool" then
      approve.request(m.request_id, m.request, M.cwd)
    else
      M.client:respond_error(m.request_id, "not supported by this editor")
    end
  elseif kind == "control_cancel_request" then
    approve.cancel(m.request_id)
  elseif kind == "system" then
    if m.subtype == "init" then
      M.session_id = m.session_id
      M.status.model = m.model or M.status.model
      M.status.mode = m.permissionMode or M.status.mode
      M.refresh_status()
    elseif m.subtype == "status" then
      M.status.mode = m.permissionMode or M.status.mode
      if m.status == "compacting" then
        activity = "Compacting"
      end
    elseif m.subtype == "compact_boundary" then
      M.add({ kind = "info", text = "Conversation compacted" })
    end
  elseif kind == "rate_limit_event" then
    local five = vim.tbl_get(m, "rate_limit_info", "unifiedWindows", "five_hour", "utilization")
    M.status.limit = five and math.floor(five * 100 + 0.5) or M.status.limit
  end
end

-- Process --------------------------------------------------------------------

local function on_exit(why, stderr)
  M.client = nil
  approve.reset()
  set_busy(false)
  M.add({
    kind = "error",
    text = ("Claude Code exited (%s). Your next message resumes the conversation.%s"):format(
      why,
      stderr ~= "" and "\n" .. stderr or ""
    ),
  })
end

--- Starts the CLI when it is not running.
function M.connect()
  if M.client then
    return true
  end
  M.cwd = M.cwd or vim.fn.getcwd()
  view.cwd = M.cwd
  local mode = M.status.mode or config.values.permission_mode
  M.status.mode = mode
  local client, err = Client.start({
    cwd = M.cwd,
    resume = M.session_id,
    model = M.model or config.values.model,
    mode = mode,
    on_message = on_message,
    on_exit = on_exit,
  })
  if not client then
    M.add({ kind = "error", text = "Could not start Claude Code: " .. err })
    return false
  end
  M.client = client
  client:request({ subtype = "initialize" }, function(res)
    if res then
      M.commands = res.commands or {}
      M.models = res.models or {}
      if not M.status.model and M.models[1] then
        M.status.model = M.models[1].resolvedModel
      end
      M.refresh_status()
    end
  end)
  return true
end

--- Ends the current conversation. With a session, continues that one.
---@param session? {id:string, blocks:table[]}
function M.new(session)
  if M.client then
    M.client:stop()
    M.client = nil
  end
  approve.reset()
  set_busy(false)
  M.session_id = session and session.id
  M.cwd = vim.fn.getcwd()
  view.cwd = M.cwd
  M.status = { mode = M.status.mode, limit = M.status.limit, model = M.status.model }
  context.selections = {}
  reset_transcript(session and session.blocks)
  M.connect()
  if session then
    refresh_context()
  end
  M.refresh_status()
end

function M.shutdown()
  if M.client then
    M.client:stop()
  end
end

-- Actions --------------------------------------------------------------------

local function command_new()
  M.new()
end

local local_commands = {
  clear = command_new,
  new = command_new,
  reset = command_new,
  resume = function()
    require("claude.sessions").pick()
  end,
  model = function(arg)
    if arg ~= "" then
      M.set_model(arg)
    else
      M.pick_model()
    end
  end,
  exit = ui.close,
  quit = ui.close,
}

-- Offered by completion next to the commands of the CLI, which does not list all of these.
M.own_commands = {
  { name = "new", description = "Start a new chat" },
  { name = "clear", description = "Start a new chat" },
  { name = "resume", description = "Continue an earlier chat of this project" },
  { name = "model", description = "Switch the model", argumentHint = "[model]" },
  { name = "exit", description = "Close the Claude window" },
  { name = "quit", description = "Close the Claude window" },
}

---@param prompt string
---@param keep? fun(text:string) called when the prompt should stay in the input after all
function M.send(prompt, keep)
  prompt = vim.trim(prompt)
  if prompt == "" then
    return
  end
  if M.history[#M.history] ~= prompt then
    M.history[#M.history + 1] = prompt
  end
  local name, arg = prompt:match("^/(%S+)%s*(.*)$")
  if name and local_commands[name] then
    return local_commands[name](arg)
  end
  if keep and approve.intercept(prompt, M.send, keep) then
    return
  end
  if not M.connect() then
    return
  end
  M.add({ kind = "user", text = prompt })
  M.client:send(context.expand(prompt, M.cwd))
  set_busy(true)
  vim.schedule(ui.scroll_to_end)
end

function M.interrupt()
  if M.client and M.busy then
    M.client:request({ subtype = "interrupt" })
  end
end

function M.set_model(model)
  M.model = model
  if not M.connect() then
    return
  end
  M.client:request({ subtype = "set_model", model = model }, function(res, err)
    if err then
      return util.warn("Could not switch model: " .. err)
    end
    M.status.model = res.model or model
    M.refresh_status()
  end)
end

function M.set_mode(mode)
  if not M.connect() then
    return
  end
  M.client:request({ subtype = "set_permission_mode", mode = mode }, function(res, err)
    if err then
      return util.warn("Could not switch mode: " .. err)
    end
    M.status.mode = res.mode or mode
    M.refresh_status()
  end)
end

function M.pick_model()
  if #M.models == 0 then
    M.connect()
    return util.warn("Claude Code is still starting, try again in a moment")
  end
  util.select(M.models, {
    prompt = "Claude model",
    format_item = function(m)
      return m.displayName .. (m.description and ("  " .. m.description) or "")
    end,
  }, function(m)
    M.set_model(m.value)
  end)
end

function M.pick_mode()
  util.select(M.modes, {
    prompt = "Permission mode",
    format_item = function(m)
      return ("%-10s %s"):format(m.label, m.desc)
    end,
  }, function(m)
    M.set_mode(m.id)
  end)
end

--- ask -> auto-edit -> plan, as Shift-Tab does in the CLI.
function M.cycle_mode()
  local nxt = { default = "acceptEdits", acceptEdits = "plan" }
  M.set_mode(nxt[M.status.mode or "default"] or "default")
end

--- Expands or folds the tool call under the cursor. On a waiting edit, opens the diff.
function M.toggle_block()
  local block = render.block_at(view, vim.api.nvim_win_get_cursor(0)[1])
  if not block or block.kind ~= "tool" then
    return
  end
  if block.pending then
    return approve.present(block.pending, true)
  end
  block.expanded = not block.expanded
  render.update(view, { select(2, render.block_at(view, vim.api.nvim_win_get_cursor(0)[1])) })
end

--- Opens the file of the tool call under the cursor.
function M.open_file()
  local block = render.block_at(view, vim.api.nvim_win_get_cursor(0)[1])
  local path = block and block.input and block.input.file_path
  local win = ui.editor_win()
  if not path or not win then
    return util.warn(path and "No editor window to open the file in" or "No file under the cursor")
  end
  vim.api.nvim_set_current_win(win)
  vim.cmd.edit(vim.fn.fnameescape(path))
end

--- The waiting request under the cursor, else the oldest one.
function M.decide_here(decision)
  local block = render.block_at(view, vim.api.nvim_win_get_cursor(0)[1])
  if block and block.pending then
    approve.decide(block.pending, decision)
  elseif not approve.decide_next(decision) then
    util.notify("Nothing is waiting for approval")
  end
end

function M.attach(buf)
  view.buf = buf
  view.highlighting = false
  render.update(view)
end

function M.redraw()
  render.update(view)
  M.refresh_status()
end

approve.setup(M)

return M
