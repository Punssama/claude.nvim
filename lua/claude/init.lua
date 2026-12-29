-- Claude Code inside Neovim, with its own UI. `?` in its windows shows their keys, `g?` lists all.
local approve = require("claude.approve")
local chat = require("claude.chat")
local config = require("claude.config")
local context = require("claude.context")
local inline = require("claude.inline")
local render = require("claude.render")
local ui = require("claude.ui")
local util = require("claude.util")

local M = {}

local HELP = [[
Anywhere
  <leader>aa  toggle chat            <leader>al  sidebar / float / full
  <leader>af  toggle with this file  <leader>aF  pick files to add
  <leader>as  add selection or line  <leader>ah  history
  <leader>ad  add diagnostics        <leader>ag  add git diff
  <leader>at  add terminal output    <leader>ax  fix error on this line
  <leader>ai  rewrite in place       <leader>ac  new chat
  <leader>ay  accept                 <leader>an  reject
  <leader>am  model                  <leader>ap  permission mode

Input
  <CR>     send                      <S-CR>, <A-CR>  new line
  @        files (Tab: several)      /        slash commands
  <S-Tab>  switch mode               <C-c>    stop Claude
  <C-y>    accept waiting request    <C-n>    reject it
  <Up>/<Down>  earlier prompts       <C-h>/<C-k>  to editor / chat (normal mode)

Chat
  <CR>     fold or expand a tool call, or open the waiting diff
  a r A    accept, reject, always    gf       open the file
  i        write a prompt            q        close]]

--- Every key, including those that only work while typing a prompt.
function M.help()
  util.notify(HELP)
end

-- Prompt ---------------------------------------------------------------------

local function prompt_lines()
  return vim.api.nvim_buf_get_lines(ui.input_buf, 0, -1, false)
end

local function set_prompt(text)
  local lines = util.lines(text)
  vim.api.nvim_buf_set_lines(ui.input_buf, 0, -1, false, lines)
  if ui.is_open() then
    vim.api.nvim_win_set_cursor(ui.input, { #lines, #lines[#lines] })
    ui.relayout()
  end
end

local function submit()
  local text = table.concat(prompt_lines(), "\n")
  if vim.trim(text) == "" then
    return
  end
  set_prompt("")
  M.recall = nil
  chat.send(text, set_prompt)
end

--- Adds a token to the end of the prompt and puts the cursor behind it.
local function insert_token(token)
  if not token then
    return
  end
  M.open()
  local text = table.concat(prompt_lines(), "\n")
  -- each token once, however often its key is pressed
  if not (" " .. text:gsub("%s", " ") .. " "):find(" " .. token .. " ", 1, true) then
    if text ~= "" and not text:match("%s$") then
      text = text .. " "
    end
    set_prompt(text .. token .. " ")
  end
  ui.focus_input()
end

--- Earlier prompts with <Up>/<Down> on the first/last line.
local function recall(step)
  local n = #chat.history
  local at = (M.recall or n + 1) + step
  if at < 1 or at > n + 1 then
    return
  end
  if not M.recall then
    M.draft = table.concat(prompt_lines(), "\n")
  end
  M.recall = at <= n and at or nil
  set_prompt(at <= n and chat.history[at] or M.draft or "")
end

--- Picker for the prompt: editor context first, then files and folders of the project.
---@param typed boolean opened by typing "@", which the choice replaces
local function pick_mention(typed)
  local buf, restore = ui.input_buf, util.keep_focus()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  local cwd = chat.cwd or vim.fn.getcwd()
  local chosen = {}
  Snacks.picker.files({
    title = "Add to prompt (Tab selects several)",
    cwd = cwd,
    args = vim.fn.executable("fd") + vim.fn.executable("fdfind") > 0 and { "--type", "d" } or nil,
    finder = function(opts, ctx)
      local files = require("snacks.picker.source.files").files(opts, ctx)
      return function(cb)
        for token, special in vim.spairs(context.special) do
          cb({ text = token .. " " .. special.desc, token = token, desc = special.desc })
        end
        if type(files) == "function" then
          files(cb)
        end
      end
    end,
    format = function(item, picker)
      if item.token then
        return { { item.token, "ClaudeMention" }, { "  " .. item.desc, "ClaudeDim" } }
      end
      return Snacks.picker.format.file(item, picker)
    end,
    preview = function(ctx)
      if ctx.item.token then
        ctx.preview:reset()
        ctx.preview:set_lines({ ctx.item.desc })
        return true
      end
      return Snacks.picker.preview.file(ctx)
    end,
    confirm = function(picker)
      chosen = picker:selected({ fallback = true })
      picker:close()
    end,
    on_close = function()
      if #chosen > 0 then
        local tokens = {}
        for _, item in ipairs(chosen) do
          tokens[#tokens + 1] = item.token or context.token((item.file:gsub("^%./", "")))
        end
        local text = table.concat(tokens, " ") .. " "
        local from = typed and col - 1 or col
        if vim.api.nvim_buf_get_text(buf, row - 1, 0, row - 1, from, {})[1]:match("%S$") then
          text = " " .. text
        end
        vim.api.nvim_buf_set_text(buf, row - 1, from, row - 1, col, { text })
        col = from + #text
      end
      restore({ row, col })
    end,
  })
end

-- Buffers --------------------------------------------------------------------

--- Sends keys unmapped and ahead of anything already typed.
local function feed(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "ni", false)
end

local function map_input(buf)
  local function map(modes, lhs, fn, desc)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, desc = desc })
  end
  map({ "n", "i" }, "<CR>", submit, "Send")
  map("i", "<S-CR>", function()
    feed("<C-j>")
  end, "New line")
  map("i", "<A-CR>", function()
    feed("<C-j>")
  end, "New line")
  map({ "n", "i" }, "<C-c>", chat.interrupt, "Stop Claude")
  map({ "n", "i" }, "<S-Tab>", chat.cycle_mode, "Switch permission mode")
  for lhs, decision in pairs({ ["<C-y>"] = "allow", ["<C-n>"] = "deny" }) do
    map({ "n", "i" }, lhs, function()
      if not approve.decide_next(decision) then
        feed(lhs)
      end
    end, decision == "allow" and "Accept waiting request" or "Reject waiting request")
  end
  map("i", "<Up>", function()
    if vim.fn.line(".") == 1 then
      recall(-1)
    else
      feed("<Up>")
    end
  end, "Earlier prompt")
  map("i", "<Down>", function()
    if vim.fn.line(".") == vim.fn.line("$") then
      recall(1)
    else
      feed("<Down>")
    end
  end, "Later prompt")
  map("i", "@", function()
    local col = vim.fn.col(".")
    local before = vim.api.nvim_get_current_line():sub(col - 1, col - 1)
    feed("@")
    if before == "" or before:match("%s") then
      vim.schedule(function()
        pick_mention(true)
      end)
    end
  end, "Add file or context")
  map("n", "q", ui.close, "Close Claude")
  map("n", "?", util.show_keys, "Show keys")
  map("n", "g?", M.help, "All Claude keys")
  for _, dir in ipairs({ "h", "k" }) do
    map("n", "<C-" .. dir .. ">", function()
      ui.leave(dir)
    end, "Leave prompt")
    map("n", "<C-w>" .. dir, function()
      ui.leave(dir)
    end, "Leave prompt")
  end
end

local function map_chat(buf)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = desc })
  end
  -- stylua: ignore start
  map("<CR>", chat.toggle_block, "Expand tool call")
  map("<Tab>", chat.toggle_block, "Expand tool call")
  map("a", function() chat.decide_here("allow") end, "Accept")
  map("r", function() chat.decide_here("deny") end, "Reject")
  map("A", function() chat.decide_here("always") end, "Always accept")
  map("gf", chat.open_file, "Open file")
  map("i", ui.focus_input, "Write a prompt")
  map("<C-j>", ui.focus_input, "Write a prompt")
  map("<C-c>", chat.interrupt, "Stop Claude")
  map("q", ui.close, "Close Claude")
  map("?", util.show_keys, "Show keys")
  map("g?", M.help, "All Claude keys")
  -- stylua: ignore end
end

-- Actions --------------------------------------------------------------------

function M.open(layout)
  if ui.ensure_buffers() then
    map_input(ui.input_buf)
    map_chat(ui.chat_buf)
    chat.attach(ui.chat_buf)
    ui.setup_autocmds(chat.redraw)
  end
  local here = ui.is_open() and vim.api.nvim_win_get_tabpage(ui.chat) == vim.api.nvim_get_current_tabpage()
  if not here or (layout and layout ~= ui.layout) then
    ui.open(layout)
  end
  chat.connect()
  chat.refresh_status()
end

function M.toggle()
  if ui.focused() then
    vim.cmd.stopinsert()
    ui.close()
  else
    M.open()
    ui.focus_input()
  end
end

function M.cycle_layout()
  local nxt = { sidebar = "float", float = "full", full = "sidebar" }
  M.open(ui.is_open() and nxt[ui.layout] or nil)
  ui.focus_input(false)
end

function M.add_selection()
  local first, last = context.range()
  local buf = vim.api.nvim_get_current_buf()
  local token = context.selection(buf, first, last, chat.cwd)
  feed("<Esc>")
  vim.schedule(function()
    insert_token(token)
  end)
end

--- Opens the chat with the current file in the prompt. Pressed inside the chat, closes it.
function M.toggle_with_file()
  if ui.focused() then
    return M.toggle()
  end
  local token = context.file(0, chat.cwd)
  if token then
    insert_token(token)
  else
    M.toggle()
  end
end

--- Opens the chat and picks files for the prompt.
function M.add_files()
  M.open()
  ui.focus_input()
  -- once insert mode has started, so that the picker returns to it
  vim.defer_fn(function()
    pick_mention(false)
  end, 30)
end

function M.fix_line()
  local buf, lnum = vim.api.nvim_get_current_buf(), vim.fn.line(".")
  local items = vim.diagnostic.get(buf, { lnum = lnum - 1 })
  if #items == 0 then
    return util.notify("No diagnostics on this line")
  end
  local count = vim.api.nvim_buf_line_count(buf)
  local token = context.selection(buf, math.max(1, lnum - 10), math.min(count, lnum + 10), chat.cwd)
  M.open()
  chat.send(("Fix this in %s:\n%s"):format(token, context.format_diagnostics(items, chat.cwd)))
end

function M.rewrite()
  local first, last = context.range()
  feed("<Esc>")
  vim.schedule(function()
    inline.start(first, last)
  end)
end

function M.accept()
  if inline.active() then
    inline.accept()
  elseif not approve.decide_next("allow") then
    util.notify("Nothing is waiting for approval")
  end
end

function M.reject()
  if inline.active() then
    inline.reject()
  elseif not approve.decide_next("deny") then
    util.notify("Nothing is waiting for approval")
  end
end

function M.new()
  M.open()
  chat.new()
  ui.focus_input()
end

-- stylua: ignore
M.keys = {
  { "<leader>aa", function() M.toggle() end, desc = "Toggle Chat" },
  { "<leader>al", function() M.cycle_layout() end, desc = "Switch Layout" },
  { "<leader>as", function() M.add_selection() end, desc = "Add Selection", mode = { "n", "x" } },
  { "<leader>af", function() M.toggle_with_file() end, desc = "Toggle Chat with This File" },
  { "<leader>aF", function() M.add_files() end, desc = "Add Files…" },
  { "<leader>ad", function() insert_token("@diagnostics") end, desc = "Add Diagnostics" },
  { "<leader>ag", function() insert_token("@diff") end, desc = "Add Git Diff" },
  { "<leader>at", function() insert_token("@terminal") end, desc = "Add Terminal Output" },
  { "<leader>ax", function() M.fix_line() end, desc = "Fix Error on Line" },
  { "<leader>ai", function() M.rewrite() end, desc = "Rewrite in Place", mode = { "n", "x" } },
  { "<leader>ay", function() M.accept() end, desc = "Accept" },
  { "<leader>an", function() M.reject() end, desc = "Reject" },
  { "<leader>ac", function() M.new() end, desc = "New Chat" },
  { "<leader>ah", function() require("claude.sessions").pick() end, desc = "History" },
  { "<leader>am", function() chat.pick_model() end, desc = "Model" },
  { "<leader>ap", function() chat.pick_mode() end, desc = "Permission Mode" },
}

function M.setup(opts)
  config.setup(opts)
  render.highlights()
  local group = vim.api.nvim_create_augroup("claude", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = render.highlights })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = chat.shutdown })
  vim.treesitter.language.register("markdown", "claude_chat")
  for _, key in ipairs(M.keys) do
    vim.keymap.set(key.mode or "n", key[1], key[2], { desc = key.desc })
  end
end

return M
