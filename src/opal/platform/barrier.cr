module Opal::Platform
  # Optimisation barrier that keeps *obj* reachable up to this point.
  #
  # Native Tree-sitter handles (`TSNode`, `TSTreeCursor`, the `TSParser*`
  # inside a `Parser`) do not keep their Crystal owner alive. In optimised
  # builds the owner can become unreachable while a native call or loop
  # still uses the handle, and its finalizer (`ts_tree_delete`,
  # `ts_parser_delete`) may run mid-call (under multi-threaded GC on native
  # targets, or during a Crystal allocation inside a yielding cursor walk on
  # any Boehm GC target including `wasm32`). Call this after the last raw use.
  @[AlwaysInline]
  def self.keep_alive(obj : Reference) : Nil
    {% if flag?(:interpreted) %}
      # Inline assembly is unavailable in the Crystal interpreter.
      _ = obj
    {% elsif flag?(:wasm32) %}
      # Empty volatile LLVM inline asm emits zero WASM instructions while
      # keeping `ptr` live in LLVM IR across the preceding call (so Boehm GC
      # / `WasmGC` root spilling keeps the owner rooted).
      ptr = obj.as(Void*)
      asm("" :: "r"(ptr) : "memory" : "volatile")
    {% else %}
      ptr = obj.as(Void*)
      asm("" :: "r"(ptr) : "memory" : "volatile")
    {% end %}
  end
end
