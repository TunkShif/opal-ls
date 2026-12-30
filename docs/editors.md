# Editors

## Neovim

Neovim 0.11 or later, with the built-in LSP client. Neovim already detects
`.cr` files as `crystal`.

Create `~/.config/nvim/lsp/opal.lua`:

```lua
return {
  cmd = { "opal", "lsp" }, -- add "--log-file", "/tmp/opal.log" to debug
  filetypes = { "crystal" },
  root_markers = { "shard.yml", ".git" },
  init_options = {
    completion = { blockStyle = "braces" }, -- or "do"
  },
}
```

Then enable it in your `init.lua`, along with inlay hints, which Neovim turns
off by default:

```lua
vim.lsp.enable("opal")
vim.lsp.inlay_hint.enable(true)
```

**Completion plugins.** opal completes method names without `()`, which
is the usual Crystal style (`puts "hi"`, `user.name`). blink.cmp adds
brackets unless you turn that off for Crystal:

```lua
require("blink.cmp").setup({
  completion = {
    accept = { auto_brackets = { blocked_filetypes = { "crystal" } } },
  },
})
```

If you use nvim-cmp with nvim-autopairs, exclude Crystal there instead:
`cmp_autopairs.on_confirm_done({ filetypes = { crystal = false } })`.

**More than one project.** To add a folder to the running server, run
`:lua vim.lsp.buf.add_workspace_folder("/path/to/other")`. Buffers under that
folder then attach to the same client. References and rename stay within one
project. Workspace symbols cover all of them.

**Macro expansion.** `opal/expandMacro` expands declaration macros, hook macros
(`inherited`, `included`, `extended`, `method_added`, `finished`), inline
macros, built-in accessors, and value-position macros directly from Opal's
native evaluator — including on unsaved buffers and uncompilable files. This
command shows the expansion in a floating window:

```lua
vim.api.nvim_create_user_command("CrystalExpand", function()
  local params = vim.lsp.util.make_position_params(0, "utf-16")
  vim.lsp.buf_request(0, "opal/expandMacro", params, function(err, res)
    if err then return vim.notify(err.message, vim.log.levels.WARN) end
    local lines = { "# " .. res.message }
    for _, e in ipairs(res.expansions) do
      table.insert(lines, "# " .. e.original)
      for _, s in ipairs(e.steps) do vim.list_extend(lines, vim.split(s.source, "\n")) end
    end
    vim.lsp.util.open_floating_preview(lines, "crystal")
  end)
end, {})
```

## VS Code

Opal ships a standalone VS Code extension in [editors/vscode/](../editors/vscode/)
that bundles Crystal and ECR syntax highlighting (fetched at build time from
`crystal-lang-tools/vscode-crystal-lang`), all `opal.*` settings, and commands
for macro expansion, cache clearing, and syntax tree inspection.

**Install from GitHub Releases:** download `opal-crystal-<version>.vsix` from
the [releases page](https://github.com/TunkShif/opal-ls/releases) and install
it:

```sh
code --install-extension opal-crystal-<version>.vsix
```

Or build it locally from `editors/vscode/`:

```sh
cd editors/vscode
npm ci
npm run package
code --install-extension opal-crystal-*.vsix
```

**Server binary:** by default the extension checks `opal.server.path`, then
`opal` on `PATH`, and otherwise auto-downloads the matching SHA-256-verified
release archive from GitHub Releases (Linux x86_64/ARM64, macOS Apple
Silicon). Disable `crystal-lang-tools.crystal-lang` if it is installed so its
compiler-based hover and definition providers do not override Opal.

**Commands:** `Opal: Expand Macro`, `Opal: Clear Cache`,
`Opal: Restart Language Server`, `Opal: Show Syntax Tree`,
`Opal: Show Server Logs`, and `Opal: Download / Update Language Server`.

## Other editors

Any LSP client that can start a stdio server works. Configure it to run
`opal lsp` for Crystal files and to send settings under the `opal`
key. The server also handles these custom requests:

| Request | Params | Result |
|---|---|---|
| `opal/expandMacro` | `{textDocument, position}` | `{status, message, expansions: [{original, steps: [{source, macros}]}]}` |
| `opal/clearCache` | none | Deletes the caches and re-indexes |
| `opal/syntaxTree` | `{textDocument}` | The file's syntax tree as an S-expression (for debugging) |
| `opal/memoryStats` | none | Process OS/GC/libc memory and internal cache attribution (for debugging / profiling) |
| `opal/perfStats` | none | Per-method request counts and latency stats (for debugging / profiling) |

