# Full native LSP entrypoint: protocol-free IDE layer plus persistent disk
# cache, toolchain discovery and formatting, and stdio LSP server.
require "./ide"
require "./compiler"
require "./cache"
require "./lsp/features"
require "./lsp/code_actions"
