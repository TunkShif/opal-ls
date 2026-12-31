# Opal for Visual Studio Code

Standalone VS Code extension for [Crystal](https://crystal-lang.org) powered by `opal` — an error-tolerant semantic front-end and language server.

## Features

- **Zero-config server setup**: uses `opal.server.path`, falls back to `opal` on `PATH`, or auto-downloads the matching SHA-256-verified release binary from GitHub Releases (Linux x86_64/ARM64, macOS Apple Silicon).
- **Standalone Crystal & ECR syntax highlighting**: Crystal, ECR, and Markdown `crystal` code-block TextMate grammars are fetched from a pinned revision of `crystal-lang-tools/vscode-crystal-lang` at build time and packaged into the `.vsix` (no separate Crystal extension required).
- **Full Opal LSP support**: completion (with block, setter, `do`, and exhaustive `case` snippets), hover, inlay hints, go-to-definition/implementation/type-definition, references, call/type hierarchy, rename, code actions, formatting, and semantic tokens.
- **Opal commands**:
  - `Opal: Expand Macro` — preview `opal/expandMacro` output in a read-only Crystal buffer.
  - `Opal: Clear Cache` — clear local/global caches and re-index.
  - `Opal: Restart Language Server` — restart `opal` without reloading VS Code.
  - `Opal: Show Syntax Tree` — inspect the Tree-sitter CST (`opal/syntaxTree`).
  - `Opal: Show Server Logs` — open the Opal output channel.
  - `Opal: Download / Update Language Server` — fetch the latest GitHub Release binary.

## Requirements

- For stdlib discovery and formatting, provide the `crystal` executable on `PATH` (or configured via `opal.compiler.path` / `CRYSTAL` in `opal.server.env`).
- Disable `crystal-lang-tools.crystal-lang` if installed so its compiler-based hover/definition/problem providers don't compete with Opal.

## Development

```sh
cd editors/vscode
npm install
npm run typecheck
npm test
npm run package
```

`npm run build` and `npm run package` automatically fetch the pinned upstream grammars via `scripts/fetch-grammars.mjs` (cached locally in gitignored `syntaxes/`). Pass `--force` to re-fetch:

```sh
node scripts/fetch-grammars.mjs --force
```

Install the generated `.vsix` locally:

```sh
code --install-extension opal-crystal-*.vsix
```
