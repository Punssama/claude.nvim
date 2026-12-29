-- Windows. The sidebar is two splits (chat + an empty host) with the bordered input floating over
-- the host; "float" and "full" are two stacked floating windows.
local config = require("claude.config")

local M = {
  layout = nil, ---@type "sidebar"|"float"|"full"|nil
  chat_buf = nil, ---@type integer
  input_buf = nil, ---@type integer
  host_buf = nil, ---@type integer
  chat = nil, ---@type integer?
  input = nil, ---@type integer?
  host = nil, ---@type integer?
  title = " Ask Claude ",
  footer = {},
  follow = true, -- keep the end of the transcript in view
  top = 1, -- first visible line after the last automatic scroll
}

local group = vim.api.nvim_create_augroup("claude_ui", { clear = true })

local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

function M.is_open()
  return valid(M.chat) and valid(M.input)
end

function M.is_ours(win)
  return win == M.chat or win == M.input or win == M.host
end

function M.focused()
  return M.is_open() and M.is_ours(vim.api.nvim_get_current_win())
end

--- A normal editing window in this tab, preferring the most recent one.
function M.editor_win()
  local function usable(win)
    return win ~= 0
      and valid(win)
      and not M.is_ours(win)
      and vim.api.nvim_win_get_config(win).relative == ""
      and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
  end
  if usable(vim.api.nvim_get_current_win()) then
    return vim.api.nvim_get_current_win()
  end
  if
    M.last_editor
    and usable(M.last_editor)
    and vim.api.nvim_win_get_tabpage(M.last_editor) == vim.api.nvim_get_current_tabpage()
  then
    return M.last_editor
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if usable(win) then
      return win
    end
  end
end

local function scratch(name, ft)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_name(buf, name)
  vim.bo[buf].filetype = ft
  return buf
end

--- Creates the buffers once. Returns true when they are new.
function M.ensure_buffers()
  if M.chat_buf and vim.api.nvim_buf_is_valid(M.chat_buf) and vim.api.nvim_buf_is_valid(M.input_buf) then
    return false
  end
  M.chat_buf = scratch("claude://chat", "claude_chat")
  vim.bo[M.chat_buf].modifiable = false
  M.input_buf = scratch("claude://input", "claude_input")
  vim.b[M.input_buf].minipairs_disable = true
  M.host_buf = scratch("claude://host", "claude_host")
  vim.bo[M.host_buf].modifiable = false
  return true
end

local function set_opts(win, opts)
  for k, v in pairs(opts) do
    vim.api.nvim_set_option_value(k, v, { win = win, scope = "local" })
  end
end

local plain = {
  number = false,
  relativenumber = false,
  signcolumn = "no",
  foldcolumn = "0",
  foldenable = false,
  colorcolumn = "",
  cursorline = false,
  list = false,
  spell = false,
  winbar = "",
}

local function style_windows()
  set_opts(M.chat, plain)
  set_opts(M.chat, {
    statuscolumn = " ",
    wrap = true,
    linebreak = true,
    breakindent = true,
    scrolloff = 0,
    conceallevel = 2,
    concealcursor = "nc",
    winfixbuf = true,
  })
  set_opts(M.input, plain)
  set_opts(M.input, { wrap = true, linebreak = true, scrolloff = 0, winfixbuf = true })
  vim.api.nvim_win_call(M.input, function()
    vim.fn.clearmatches()
    vim.fn.matchadd("ClaudeMention", [[\v(^|\s)\zs\@("[^"]*"|\S+)]])
    vim.fn.matchadd("ClaudeMention", [[\v%1l^/\S+]])
  end)
  if valid(M.host) then
    set_opts(M.host, plain)
    set_opts(
      M.host,
      { statusline = " ", winfixheight = true, winfixwidth = true, winfixbuf = true, fillchars = "eob: " }
    )
    set_opts(M.chat, { winfixwidth = true })
  end
end

local function input_rows()
  local limits = config.values.input_height
  local n = limits.min
  if valid(M.input) then
    n = vim.api.nvim_win_text_height(M.input, {}).all
  end
  return math.max(limits.min, math.min(limits.max, n))
end

local function geometry(layout)
  local cols, lines = vim.o.columns, vim.o.lines - vim.o.cmdheight - 1
  if layout == "full" then
    return { row = 0, col = 0, width = cols - 2, height = lines }
  end
  local f = config.values.float
  local width, height = math.floor(cols * f.width), math.floor(lines * f.height)
  return { row = math.floor((lines - height) / 2), col = math.floor((cols - width) / 2), width = width, height = height }
end

local function border(cfg)
  return vim.tbl_extend("force", cfg, {
    border = "rounded",
    title = M.title,
    title_pos = "left",
    footer = #M.footer > 0 and M.footer or nil,
    footer_pos = #M.footer > 0 and "right" or nil,
  })
end

local function float_configs(layout, rows)
  local g = geometry(layout)
  -- both windows have a border of two rows
  local chat_height = math.max(g.height - rows - 4, 3)
  return {
    relative = "editor",
    row = g.row,
    col = g.col,
    width = g.width,
    height = chat_height,
    border = "rounded",
    title = " Claude ",
    title_pos = "center",
  },
    border({ relative = "editor", row = g.row + chat_height + 2, col = g.col, width = g.width, height = rows })
end

local function host_config(rows)
  return border({
    relative = "win",
    win = M.host,
    row = 0,
    col = 0,
    width = math.max(vim.api.nvim_win_get_width(M.host) - 2, 10),
    height = rows,
    zindex = 40,
  })
end

--- Re-applies sizes after the prompt grew, the editor was resized or the layout changed.
function M.relayout()
  if not M.is_open() then
    return
  end
  local rows = input_rows()
  if M.layout == "sidebar" then
    if not valid(M.host) then
      return
    end
    if vim.api.nvim_win_get_height(M.host) ~= rows + 2 then
      vim.api.nvim_win_set_height(M.host, rows + 2)
    end
    vim.api.nvim_win_set_config(M.input, host_config(math.max(1, vim.api.nvim_win_get_height(M.host) - 2)))
  else
    local chat, input = float_configs(M.layout, rows)
    vim.api.nvim_win_set_config(M.chat, chat)
    vim.api.nvim_win_set_config(M.input, input)
  end
end

---@param title string|{[1]:string,[2]:string}[]
---@param chunks {[1]:string,[2]:string}[]
function M.set_border(title, chunks)
  M.title, M.footer = title, chunks
  if M.is_open() then
    vim.api.nvim_win_set_config(M.input, { title = title, title_pos = "left", footer = chunks, footer_pos = "right" })
  end
end

function M.open(layout)
  M.close()
  M.layout = layout or M.layout or config.values.layout
  local cur = vim.api.nvim_get_current_win()
  if M.editor_win() == cur then
    M.last_editor = cur
  end
  local rows = config.values.input_height.min
  if M.layout == "sidebar" then
    local width = math.max(40, math.floor(vim.o.columns * config.values.sidebar_width))
    M.chat = vim.api.nvim_open_win(M.chat_buf, false, { split = "right", win = -1, width = width })
    M.host = vim.api.nvim_open_win(M.host_buf, false, { split = "below", win = M.chat, height = rows + 2 })
    M.input = vim.api.nvim_open_win(M.input_buf, false, host_config(rows))
  else
    local chat, input = float_configs(M.layout, rows)
    M.chat = vim.api.nvim_open_win(M.chat_buf, false, chat)
    M.input = vim.api.nvim_open_win(M.input_buf, false, input)
  end
  style_windows()
  M.relayout()
  M.scroll_to_end()
end

function M.close()
  local wins = { M.input, M.host, M.chat }
  local was_focused = M.focused()
  M.input, M.host, M.chat = nil, nil, nil
  for _, win in pairs(wins) do
    if valid(win) then
      -- closing the last window of a tab fails, so give the tab an empty one first
      if not pcall(vim.api.nvim_win_close, win, true) then
        vim.api.nvim_open_win(vim.api.nvim_create_buf(true, false), true, { split = "left", win = win })
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
  if was_focused then
    vim.cmd.stopinsert()
    local win = M.editor_win()
    if win then
      vim.api.nvim_set_current_win(win)
    end
  end
end

function M.focus_input(insert)
  if not M.is_open() then
    return
  end
  if vim.api.nvim_win_get_tabpage(M.input) ~= vim.api.nvim_get_current_tabpage() then
    M.open()
  end
  vim.api.nvim_set_current_win(M.input)
  if insert ~= false then
    vim.cmd("startinsert!")
  end
end

function M.focus_chat()
  if M.is_open() then
    vim.cmd.stopinsert()
    vim.api.nvim_set_current_win(M.chat)
  end
end

--- Leaves the input in a direction. Splits cannot be reached from a float with <C-w>, so go through the host.
function M.leave(dir)
  vim.cmd.stopinsert()
  if valid(M.host) then
    vim.cmd("noautocmd call nvim_set_current_win(" .. M.host .. ")")
    vim.cmd.wincmd(dir)
    if vim.api.nvim_get_current_win() == M.host then
      vim.api.nvim_set_current_win(M.input)
    end
  elseif dir == "k" then
    M.focus_chat()
  end
end

--- True when new output should keep the transcript scrolled to its end.
function M.should_follow()
  if valid(M.chat) and vim.api.nvim_get_current_win() == M.chat then
    return vim.api.nvim_win_get_cursor(M.chat)[1] >= vim.api.nvim_buf_line_count(M.chat_buf)
  end
  return M.follow
end

function M.scroll_to_end()
  M.follow = true
  if valid(M.chat) then
    local last = vim.api.nvim_buf_line_count(M.chat_buf)
    local text = vim.api.nvim_buf_get_lines(M.chat_buf, last - 1, last, false)[1] or ""
    vim.api.nvim_win_set_cursor(M.chat, { last, #text })
    vim.api.nvim_win_call(M.chat, function()
      vim.cmd("normal! zb")
      M.top = vim.fn.line("w0")
    end)
  end
end

--- The user scrolled: following stops when they move up and resumes at the end.
local function on_scroll()
  if not valid(M.chat) or vim.api.nvim_win_get_tabpage(M.chat) ~= vim.api.nvim_get_current_tabpage() then
    return
  end
  if vim.fn.line("w$", M.chat) >= vim.api.nvim_buf_line_count(M.chat_buf) then
    M.follow = true
  elseif vim.fn.line("w0", M.chat) < (M.top or 1) then
    M.follow = false
  end
end

function M.chat_width()
  return valid(M.chat) and vim.api.nvim_win_get_width(M.chat) - 2 or 80
end

---@param on_width_change fun()
function M.setup_autocmds(on_width_change)
  vim.api.nvim_clear_autocmds({ group = group })
  vim.api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if win == M.host and valid(M.input) then
        vim.api.nvim_set_current_win(M.input)
      elseif not M.is_ours(win) and vim.api.nvim_win_get_config(win).relative == "" then
        M.last_editor = win
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinScrolled", { group = group, callback = on_scroll })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      if M.is_ours(tonumber(ev.match)) then
        vim.schedule(function()
          if M.chat and not (valid(M.chat) and valid(M.input) and (M.layout ~= "sidebar" or valid(M.host))) then
            M.close()
          end
        end)
      end
    end,
  })
  local width
  vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
    group = group,
    callback = function()
      if not M.is_open() then
        return
      end
      M.relayout()
      if M.chat_width() ~= width then
        width = M.chat_width()
        on_width_change()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = M.input_buf,
    callback = M.relayout,
  })
end

return M
