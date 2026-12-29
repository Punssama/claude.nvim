local M = {}

function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "Claude" })
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

--- which-key popup with the keys of the current window.
function M.show_keys()
  require("which-key").show({ global = false })
end

---@return string[]
function M.lines(text)
  return vim.split((text:gsub("\r", "")), "\n", { plain = true })
end

function M.relpath(path, cwd)
  if not path or path == "" then
    return ""
  end
  return vim.fs.relpath(cwd or vim.fn.getcwd(), path) or vim.fn.fnamemodify(path, ":~")
end

function M.truncate(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  width = math.max(width, 1)
  local out = vim.fn.strcharpart(text, 0, width - 1)
  while out ~= "" and vim.fn.strdisplaywidth(out) > width - 1 do
    out = vim.fn.strcharpart(out, 0, vim.fn.strchars(out) - 1)
  end
  return out .. "…"
end

--- Remembers window, cursor and insert mode. The returned function brings them back after a picker,
--- whose own cleanup is scheduled and would otherwise win.
function M.keep_focus()
  local win = vim.api.nvim_get_current_win()
  local insert = vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
  local pos = vim.api.nvim_win_get_cursor(win)
  ---@param at? integer[] cursor position to use instead
  return function(at)
    vim.defer_fn(function()
      if not vim.api.nvim_win_is_valid(win) then
        return
      end
      vim.api.nvim_set_current_win(win)
      if insert then
        local row, col = unpack(at or pos)
        local line = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), row - 1, row, false)[1] or ""
        pcall(vim.api.nvim_win_set_cursor, win, { row, col })
        vim.cmd(col >= #line and "startinsert!" or "startinsert")
      end
    end, 20)
  end
end

--- vim.ui.select that returns to where it was opened.
function M.select(items, opts, on_choice)
  local restore = M.keep_focus()
  vim.ui.select(items, opts, function(choice)
    restore()
    if choice then
      vim.defer_fn(function()
        on_choice(choice)
      end, 30)
    end
  end)
end

function M.read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

--- Added and removed line counts of two texts.
function M.diff_stat(old, new)
  local add, del = 0, 0
  for _, h in
    ipairs(vim.diff(old, new, { result_type = "indices" }) --[[@as integer[][] ]])
  do
    del, add = del + h[2], add + h[4]
  end
  return add, del
end

--- Treesitter colours without setting 'filetype', so that no LSP server or ftplugin attaches.
function M.highlight_as(buf, path)
  local ft = vim.filetype.match({ filename = path, buf = buf })
  local lang = ft and vim.treesitter.language.get_lang(ft)
  if not (lang and pcall(vim.treesitter.start, buf, lang)) and ft then
    vim.bo[buf].syntax = ft
  end
end

return M
