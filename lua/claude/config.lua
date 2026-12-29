-- Defaults. Override them through `opts` in lua/plugins/claude.lua.
local M = {}

M.values = {
  cmd = "claude",
  model = nil, -- nil = the default model of your Claude Code settings
  permission_mode = "default", -- default (ask) | acceptEdits | plan | auto
  inline_model = "sonnet", -- model for inline rewrite, which should be quick
  layout = "sidebar", -- sidebar | float | full
  sidebar_width = 0.38,
  float = { width = 0.7, height = 0.85 },
  input_height = { min = 3, max = 12 },
  max_output_lines = 200, -- lines shown when a tool call is expanded
  terminal_lines = 200, -- lines sent by @terminal
}

function M.setup(opts)
  M.values = vim.tbl_deep_extend("force", M.values, opts or {})
end

-- Variables that would make the CLI believe it runs inside another Claude session.
local drop = {
  "CLAUDECODE",
  "CLAUDE_CODE_ENTRYPOINT",
  "CLAUDE_CODE_SSE_PORT",
  "CLAUDE_CODE_SESSION_ID",
  "CLAUDE_CODE_CHILD_SESSION",
  "CLAUDE_JOB_DIR",
}

function M.env()
  local env = vim.fn.environ()
  for _, name in ipairs(drop) do
    env[name] = nil
  end
  return env
end

return M
