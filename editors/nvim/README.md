# Blood for Neovim

Filetype detection (`.blood` -> `blood`) for Neovim 0.10+, and setup instructions for Tree-sitter highlighting, which needs Neovim 0.11+.

Language server configuration (`blood lsp`) is planned for a follow-up release; this directory provides filetype detection and syntax setup only.

## 1. Filetype detection

### With `lazy.nvim` (local checkout)

```lua
{
  dir = "/path/to/blood/editors/nvim",
  name = "blood.nvim",
}
```

### With `lazy.nvim` (from GitHub)

```lua
{
  "anomalyco/blood",
  rtp = "editors/nvim",
}
```

### Manual (without a plugin manager)

Copy `ftdetect/blood.lua` into `~/.config/nvim/ftdetect/blood.lua`, or add this to `init.lua`:

```lua
vim.filetype.add({
  extension = { blood = "blood" },
})
```

To enable `//` line comments with Neovim's built-in `gc` operator:

```lua
vim.api.nvim_create_autocmd("FileType", {
  pattern = "blood",
  callback = function()
    vim.bo.commentstring = "// %s"
  end,
})
```

## 2. Tree-sitter parser and queries

Neovim 0.10 can't load this parser: it uses Tree-sitter ABI 15, and 0.10 reads only 13 and 14.

Register `https://github.com/anomalyco/tree-sitter-blood` with `nvim-treesitter` — that mirror repository holds the pre-generated `src/parser.c` alongside `src/scanner.c` and `queries/`. (If you point at a local `editors/tree-sitter/` checkout instead, `src/parser.c` is gitignored and can be regenerated locally with `npx tree-sitter generate`.)

Install the queries from `editors/tree-sitter/queries/` (or `queries/` in `tree-sitter-blood`):

```sh
mkdir -p ~/.config/nvim/queries/blood
cp editors/tree-sitter/queries/highlights.scm ~/.config/nvim/queries/blood/
cp editors/tree-sitter/queries/indents.scm ~/.config/nvim/queries/blood/
```

### `nvim-treesitter` (`main` branch, Neovim 0.12+)

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "TSUpdate",
  callback = function()
    require("nvim-treesitter.parsers").blood = {
      install_info = {
        url = "https://github.com/anomalyco/tree-sitter-blood",
        queries = "queries",
      },
    }
  end,
})
```

### `nvim-treesitter` (`master` branch, Neovim 0.11)

```lua
local parser_config = require("nvim-treesitter.parsers").get_parser_configs()
parser_config.blood = {
  install_info = {
    url = "https://github.com/anomalyco/tree-sitter-blood",
    files = { "src/parser.c", "src/scanner.c" },
    generate_requires_npm = false,
    requires_generate_from_grammar = false,
  },
  filetype = "blood",
}
```

To build from a local `editors/tree-sitter/` checkout, first run `npx tree-sitter generate` there and replace `url` with `path = "/path/to/blood/editors/tree-sitter"` (`main`) or `url = "/path/to/blood/editors/tree-sitter"` (`master`).

Then run `:TSInstall blood` inside Neovim.
