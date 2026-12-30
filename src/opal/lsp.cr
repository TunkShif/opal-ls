# Full native LSP entrypoint: protocol-free IDE layer plus persistent disk
# cache, compiler integration, residual CompilerFacts, and stdio LSP server.
require "./ide"
require "./workspace/compiler_facts"
require "./compiler"
require "./cache"
require "./lsp/features"
require "./lsp/code_actions"
