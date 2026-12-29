-- Permission requests, questions and plans that wait for the user.
local diff = require("claude.diff")
local menu = require("claude.menu")
local tools = require("claude.tools")
local ui = require("claude.ui")
local util = require("claude.util")

local M = {
  queue = {}, ---@type table[]
}

local chat -- set by M.setup to avoid a require cycle

local function is_edit(req)
  return tools.edit_tools[req.tool] and type(req.input.file_path) == "string"
end

--- What "always" would allow, in words.
local function describe(suggestions)
  local out = {}
  for _, s in ipairs(suggestions or {}) do
    local saved = s.destination and s.destination ~= "session" and " (saved to settings)" or ""
    if s.type == "setMode" then
      out[#out + 1] = s.mode == "acceptEdits" and "accept all edits" or ("mode " .. tostring(s.mode))
    elseif s.type == "addRules" then
      for _, r in ipairs(s.rules or {}) do
        out[#out + 1] = "always " .. r.toolName .. (r.ruleContent and ("(" .. r.ruleContent .. ")") or "") .. saved
      end
    elseif s.type == "addDirectories" then
      out[#out + 1] = "access " .. table.concat(vim.tbl_map(util.relpath, s.directories or {}), ", ") .. saved
    end
  end
  return #out > 0 and table.concat(out, " + ") or nil
end

--- Popping up is fine unless the user is typing something.
local function may_interrupt()
  if vim.api.nvim_get_mode().mode:sub(1, 1) ~= "n" then
    local prompt_empty = vim.api.nvim_get_current_buf() == ui.input_buf
      and vim.trim(table.concat(vim.api.nvim_buf_get_lines(ui.input_buf, 0, -1, false))) == ""
    return prompt_empty
  end
  return vim.fn.getcmdwintype() == "" and vim.fn.reg_recording() == ""
end

local function finish(req, state)
  for i, r in ipairs(M.queue) do
    if r == req then
      table.remove(M.queue, i)
      break
    end
  end
  req.done = true
  if req.block then
    req.block.pending = nil
    req.block.state = state or req.block.state
    chat.touch(req.block)
  end
  if diff.is_open(req) then
    diff.close()
  end
  if menu.is_open(req) then
    menu.close()
  end
  chat.refresh_status()
  if M.queue[1] then
    M.present(M.queue[1])
  end
end

local function allow(req, input, updates)
  chat.client:respond(req.id, {
    behavior = "allow",
    updatedInput = input or req.input,
    updatedPermissions = updates,
  })
  finish(req, "running")
end

local function deny(req, reason)
  reason = reason and vim.trim(reason) or ""
  local message = "The user rejected this tool use, so it was not run and nothing was changed."
  if reason ~= "" then
    -- without naming the user, Claude treats this text as tool output and ignores it
    message = message .. " The user gave this instruction on how to proceed instead:\n" .. reason
  else
    message = message .. " Stop and wait for the user to say how to proceed."
  end
  chat.client:respond(req.id, { behavior = "deny", message = message, interrupt = reason == "" or nil })
  finish(req, "denied")
  if reason ~= "" then
    chat.add({ kind = "info", text = "You: " .. reason })
  end
end

---@param decision "allow"|"always"|"deny"
function M.decide(req, decision)
  if not req or req.done then
    return
  end
  if req.tool == "AskUserQuestion" then
    if decision == "deny" then
      deny(req)
    else
      M.ask(req)
    end
  elseif decision == "deny" then
    vim.ui.input({ prompt = "Reject. Tell Claude what to do instead (empty = stop): " }, function(reason)
      if reason and not req.done then
        deny(req, reason)
      end
    end)
  elseif decision == "always" then
    local updates = req.suggestions
    if is_edit(req) then
      updates = { { type = "setMode", mode = "acceptEdits", destination = "session" } }
    end
    if not updates or #updates == 0 then
      return util.warn("This request can only be allowed once")
    end
    for _, u in ipairs(updates) do
      if u.type == "setMode" then
        chat.status.mode = u.mode
      end
    end
    allow(req, nil, updates)
  elseif req.tool == "ExitPlanMode" then
    chat.status.mode = "default"
    allow(req, nil, { { type = "setMode", mode = "default", destination = "session" } })
  else
    allow(req)
  end
end

--- AskUserQuestion: one picker per question.
function M.ask(req)
  local questions, answers = req.input.questions or {}, {}
  local function step(i)
    if req.done then
      return
    end
    local q = questions[i]
    if not q then
      return allow(req, vim.tbl_extend("force", req.input, { answers = answers }))
    end
    local function answer(text)
      if text and vim.trim(text) ~= "" then
        answers[q.question] = text
        vim.defer_fn(function()
          step(i + 1)
        end, 50)
      end
    end
    local restore = util.keep_focus()
    local items = {}
    for _, o in ipairs(q.options or {}) do
      items[#items + 1] =
        { text = o.label .. " " .. (o.description or ""), label = o.label, desc = o.description or "" }
    end
    items[#items + 1] = { text = "Other", label = "Other…", desc = "Type your own answer", other = true }
    Snacks.picker({
      title = q.question .. (q.multiSelect and "  (Tab selects several)" or ""),
      items = items,
      layout = { preset = "select" },
      on_close = function()
        restore()
      end,
      format = function(item)
        return { { item.label, "ClaudeKey" }, { "  " .. item.desc, "ClaudeDim" } }
      end,
      confirm = function(picker, item)
        local chosen = q.multiSelect and picker:selected({ fallback = true }) or { item }
        picker:close()
        local labels, other = {}, false
        for _, c in ipairs(chosen) do
          if c.other then
            other = true
          else
            labels[#labels + 1] = c.label
          end
        end
        if other then
          vim.defer_fn(function()
            vim.ui.input({ prompt = q.question .. " " }, function(text)
              if text and vim.trim(text) ~= "" then
                labels[#labels + 1] = text
                answer(table.concat(labels, ", "))
              end
            end)
          end, 50)
        else
          answer(table.concat(labels, ", "))
        end
      end,
    })
  end
  step(1)
end

local answers = {
  allow = {
    "a",
    "y",
    "yes",
    "ok",
    "okay",
    "accept",
    "i accept",
    "allow",
    "approve",
    "có",
    "đồng ý",
    "chấp nhận",
  },
  always = { "always", "luôn" },
  deny = { "r", "n", "no", "reject", "deny", "không", "từ chối" },
}

--- An answer typed into the prompt while a request waits: "a", "ok", "no" and so on.
---@return "allow"|"always"|"deny"|nil
function M.typed_answer(text)
  text = vim.trim(text):gsub("[%.!]+$", "")
  if text == "A" then
    return "always"
  end
  text = vim.fn.tolower(text)
  for decision, words in pairs(answers) do
    if vim.tbl_contains(words, text) then
      return decision
    end
  end
end

--- Handles a prompt sent while a request waits. Returns false when nothing waits.
---@param text string
---@param send fun(text:string)
---@param keep fun(text:string) puts the text back into the prompt
function M.intercept(text, send, keep)
  local req = M.queue[1]
  if not req then
    return false
  end
  local decision = M.typed_answer(text)
  if decision then
    M.decide(req, decision)
    return true
  end
  local function reject()
    deny(req, text)
  end
  local function accept()
    M.decide(req, "allow")
    send(text)
  end
  local choices = {
    { label = "Reject, and tell Claude this instead", run = reject },
    { label = "Accept, then send this message", run = accept },
  }
  if req.tool == "AskUserQuestion" then
    choices = { { label = "Dismiss the question, and tell Claude this", run = reject } }
  end
  local restore = util.keep_focus()
  vim.ui.select(choices, {
    prompt = "Claude is waiting: " .. tools.name(req.tool),
    format_item = function(c)
      return c.label
    end,
  }, function(c)
    restore()
    vim.defer_fn(function()
      if not c then
        keep(text)
      elseif req.done then
        send(text)
      else
        c.run()
      end
    end, 30)
  end)
  return true
end

--- Opens the diff, question or menu of a request, or only announces it while the user is typing.
function M.present(req, force)
  local popup = is_edit(req) or req.tool == "AskUserQuestion"
  if popup and (force or may_interrupt()) then
    if is_edit(req) then
      diff.open(req, M.decide)
    else
      M.ask(req)
    end
  elseif ui.focused() and (force or may_interrupt()) then
    menu.open(req, M.decide)
  elseif popup or not ui.focused() then
    util.notify(
      ("Claude is waiting: %s %s\n<leader>ay accept, <leader>an reject"):format(
        tools.name(req.tool),
        tools.arg(req.tool, req.input, req.cwd)
      )
    )
  end
end

--- Handles a can_use_tool request.
function M.request(id, r, cwd)
  local req = {
    id = id,
    tool = r.tool_name,
    input = r.input or vim.empty_dict(),
    suggestions = r.permission_suggestions,
    cwd = cwd,
  }
  local block = chat.tool_block(r.tool_use_id, r.tool_name, r.input)
  req.block = block

  local keys
  if req.tool == "AskUserQuestion" then
    keys = { { "a", "answer" }, { "r", "dismiss" } }
  elseif req.tool == "ExitPlanMode" then
    if type(req.input.plan) == "string" then
      chat.add({ kind = "plan", text = req.input.plan }, block)
    end
    keys = { { "a", "start working" }, { "r", "keep planning" } }
  else
    keys = { { "a", "accept" }, { "r", "reject" } }
    local always = is_edit(req) and "accept all edits" or describe(req.suggestions)
    if always then
      keys[#keys + 1] = { "A", always }
    end
    if is_edit(req) then
      keys[#keys + 1] = { "⏎", "diff" }
    end
  end
  req.keys = keys
  block.pending = req
  M.queue[#M.queue + 1] = req
  chat.touch(block)
  chat.refresh_status()
  if #M.queue == 1 then
    M.present(req)
  end
end

--- Claude withdrew a request, or the turn ended.
function M.cancel(id)
  for _, req in ipairs(vim.list_extend({}, M.queue)) do
    if not id or req.id == id then
      finish(req, "stopped")
    end
  end
end

function M.reset()
  for _, req in ipairs(M.queue) do
    req.done = true
  end
  M.queue = {}
  diff.close()
  menu.close()
end

--- Decides the oldest waiting request. Returns false when there is none.
function M.decide_next(decision)
  local req = M.queue[1]
  if not req then
    return false
  end
  M.decide(req, decision)
  return true
end

function M.setup(c)
  chat = c
end

return M
