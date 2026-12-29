# claude.nvim

Claude Code inside Neovim, with a native UI instead of a terminal window.

The plugin runs your installed `claude` CLI in the background, so your login, settings, MCP servers and slash
commands all keep working.

## Features

- Chat in a sidebar, a floating window or full screen, with rendered markdown and foldable tool calls
- Side-by-side diff for every proposed edit, before the file changes
- Approval menu for commands, right at the prompt
- Rewrite selected lines in place, with an inline preview
- Context from the editor: selection, files, diagnostics, git diff, terminal output, unsaved buffers
- Resume earlier conversations of the project
- Switch model and permission mode; see context usage, cost estimate and 5-hour limit in the prompt border

## Requirements

- Neovim 0.11+
- [Claude Code](https://claude.com/claude-code), logged in (developed with 2.1.358)
- [snacks.nvim](https://github.com/folke/snacks.nvim) with `picker` and `input` enabled
- [which-key.nvim](https://github.com/folke/which-key.nvim)
- Treesitter parsers `markdown` and `markdown_inline` (bundled with Neovim)
- Optional: [blink.cmp](https://github.com/saghen/blink.cmp) for slash command completion, `fd` to pick folders

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
return {
  {
    "Punssama/claude.nvim",
    main = "claude",
    event = "VeryLazy",
    dependencies = { "folke/snacks.nvim", "folke/which-key.nvim" },
    opts = {},
  },
  { "folke/which-key.nvim", opts = { spec = { { "<leader>a", group = "claude", mode = { "n", "x" } } } } },
  -- optional: complete slash commands in the prompt
  {
    "saghen/blink.cmp",
    opts = {
      sources = {
        per_filetype = { claude_input = { "claude" } },
        providers = { claude = { name = "Claude", module = "claude.blink" } },
      },
    },
  },
}
```

## Configuration

These are the defaults:

```lua
opts = {
  cmd = "claude",
  model = nil, -- nil = the default model of your Claude Code settings
  permission_mode = "default", -- default (ask) | acceptEdits | plan | auto
  inline_model = "sonnet", -- model for rewriting in place
  layout = "sidebar", -- sidebar | float | full
  sidebar_width = 0.38,
  float = { width = 0.7, height = 0.85 },
  input_height = { min = 3, max = 12 },
  max_output_lines = 200, -- lines shown when a tool call is expanded
  terminal_lines = 200, -- lines sent by @terminal
}
```

## Keys

| Key | Action |
|---|---|
| `<leader>aa` | Toggle the chat |
| `<leader>af` | Toggle the chat with the current file attached |
| `<leader>aF` | Pick files to attach |
| `<leader>as` | Attach the selection or current line |
| `<leader>ad` / `ag` / `at` | Attach diagnostics / git diff / terminal output |
| `<leader>ax` | Fix the error on this line |
| `<leader>ai` | Rewrite the selection in place: `<CR>` accepts, `<BS>` rejects |
| `<leader>ay` / `an` | Accept / reject what is waiting |
| `<leader>ac` / `ah` | New chat / history |
| `<leader>am` / `ap` | Model / permission mode |
| `<leader>al` | Switch layout |

**Prompt:** `<CR>` sends, `<S-CR>` or `<A-CR>` adds a line, `@` attaches files (`<Tab>` selects several), `/` lists
commands, `<S-Tab>` switches the permission mode, `<C-c>` stops Claude.

**Chat:** `<CR>` expands a tool call, `a` / `r` / `A` accept, reject or always accept, `gf` opens the file.

**Diff:** `a` accept, `r` reject with a reason, `A` accept all edits of this chat, `n` / `N` next or previous change,
`q` decide later.

`?` shows the keys of the current window.

## Notes

- "Always" can save a permanent rule to your Claude Code settings. The option says "saved to settings" when it does.
- Claude edits files on disk. The diff warns when the file has unsaved changes in Neovim.
- Approvals use `--permission-prompt-tool stdio`, which `claude --help` does not fully document. If they stop working
  after a CLI update, start with `lua/claude/client.lua`.

This is an unofficial plugin and is not affiliated with Anthropic.
