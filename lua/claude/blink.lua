-- blink.cmp source: slash commands at the start of the prompt.
local M = {}

function M.new()
  return setmetatable({}, { __index = M })
end

function M:enabled()
  return vim.bo.filetype == "claude_input"
end

function M:get_trigger_characters()
  return { "/" }
end

function M:get_completions(ctx, callback)
  local items, exact = {}, false
  local before = ctx.line:sub(1, ctx.cursor[2])
  if ctx.cursor[1] == 1 and before:match("^/[^%s/]*$") then
    local seen = {}
    local chat = require("claude.chat")
    for _, c in ipairs(vim.list_extend(vim.deepcopy(chat.own_commands), chat.commands)) do
      if not seen[c.name] then
        seen[c.name] = true
        exact = exact or before == "/" .. c.name
        items[#items + 1] = {
          label = "/" .. c.name,
          filterText = c.name,
          kind = require("blink.cmp.types").CompletionItemKind.Event,
          labelDetails = { description = c.argumentHint },
          documentation = { kind = "plaintext", value = c.description or "" },
          textEdit = {
            newText = "/" .. c.name .. " ",
            range = {
              start = { line = 0, character = 0 },
              ["end"] = { line = 0, character = ctx.cursor[2] },
            },
          },
        }
      end
    end
  end
  -- nothing left to complete: hide the menu so that Enter sends the command
  callback({ items = exact and {} or items, is_incomplete_forward = true, is_incomplete_backward = true })
end

return M
