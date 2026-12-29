require "../text/text_edit"
require "./tree"

module Opal::Syntax
  # Wraps a `TSParser`. Not thread-safe; use one parser per thread or check
  # one out via `.borrow` / `.parse` / `.with_tree`.
  class Parser
    MAX_POOL = 16

    @@live_parsers = Atomic(Int64).new(0_i64)
    @@pool = [] of Parser
    @@pool_lock = Mutex.new

    def self.live_count : Int64
      @@live_parsers.get
    end

    def self.pool_size : Int32
      @@pool_lock.synchronize { @@pool.size }
    end

    # Checks out a reusable `Parser` from the process-wide pool. Pair with
    # `.checkin` (or prefer `.borrow`).
    def self.checkout : Parser
      @@pool_lock.synchronize { @@pool.pop? } || new
    end

    # Returns *parser* to the process-wide pool (or disposes it if full).
    def self.checkin(parser : Parser) : Nil
      return if parser.disposed?
      dispose_excess = false
      @@pool_lock.synchronize do
        if @@pool.size < MAX_POOL
          @@pool << parser
        else
          dispose_excess = true
        end
      end
      parser.dispose if dispose_excess
    end

    # Checks out a reusable `Parser` from the process-wide pool, yields it,
    # and returns it (or disposes it if the pool is full). Thread-safe and
    # re-entrancy-safe: concurrent or nested borrows receive distinct parsers.
    def self.borrow(&)
      parser = checkout
      begin
        yield parser
      ensure
        checkin(parser)
      end
    end

    # Parses *text* using a pooled parser; the caller owns the returned `Tree`.
    def self.parse(text : String) : Tree
      borrow(&.parse(text))
    end

    # Parses *ranges* of *text* using a pooled parser; the caller owns the returned `Tree`.
    def self.parse_ranges(text : String, ranges : Array(TextRange), line_index : LineIndex = LineIndex.new(text)) : Tree
      borrow(&.parse_ranges(text, ranges, line_index))
    end

    # Parses *text* using a pooled parser, yields the transient `Tree`, and
    # deterministically disposes it on scope exit. The parser is returned to
    # the pool before yielding, so nested borrows inside the block reuse it.
    def self.with_tree(text : String, &)
      tree = parse(text)
      begin
        yield tree
      ensure
        tree.dispose
      end
    end

    # Like `.with_tree`, for `parse_ranges`.
    def self.with_ranges(text : String, ranges : Array(TextRange), line_index : LineIndex = LineIndex.new(text), &)
      tree = parse_ranges(text, ranges, line_index)
      begin
        yield tree
      ensure
        tree.dispose
      end
    end

    @raw : LibTreeSitter::TSParser*
    @disposed = false

    def initialize
      @raw = LibTreeSitter.ts_parser_new
      unless LibTreeSitter.ts_parser_set_language(@raw, Grammar.language)
        LibTreeSitter.ts_parser_delete(@raw)
        @raw = Pointer(LibTreeSitter::TSParser).null
        @disposed = true
        raise "incompatible tree-sitter-crystal ABI #{Grammar.abi_version}"
      end
      @@live_parsers.add(1)
    end

    def disposed? : Bool
      @disposed
    end

    def dispose : Nil
      return if @disposed
      @disposed = true
      @@live_parsers.sub(1)
      LibTreeSitter.ts_parser_delete(@raw)
      @raw = Pointer(LibTreeSitter::TSParser).null
    end

    def finalize
      dispose
    end

    def parse(text : String) : Tree
      build(text, LineIndex.new(text), nil)
    end

    # Parses only the byte *ranges* of *text*, as if they were concatenated.
    # Node positions stay in *text* coordinates. Used to look inside macro
    # bodies, which the grammar keeps as opaque `macro_content`.
    def parse_ranges(text : String, ranges : Array(TextRange), line_index : LineIndex = LineIndex.new(text)) : Tree
      ts_ranges = ranges.map do |r|
        LibTreeSitter::TSRange.new(start_byte: r.start, end_byte: r.end,
          start_point: ts_point(line_index.point(r.start)), end_point: ts_point(line_index.point(r.end)))
      end
      unless LibTreeSitter.ts_parser_set_included_ranges(@raw, ts_ranges.to_unsafe, ts_ranges.size)
        raise ArgumentError.new("included ranges must be ordered and non-overlapping")
      end
      build(text, line_index, nil)
    ensure
      LibTreeSitter.ts_parser_set_included_ranges(@raw, Pointer(LibTreeSitter::TSRange).null, 0)
      Syntax.keep_alive(self)
    end

    # Applies *edits* (each in offsets of the text produced by the previous
    # edit, like LSP incremental changes) and reparses incrementally.
    def reparse(old : Tree, edits : Enumerable(TextEdit)) : Tree
      raw = LibTreeSitter.ts_tree_copy(old)
      Syntax.keep_alive(old)
      text = old.text
      index = old.line_index
      edits.each do |edit|
        new_text = edit.apply(text)
        new_index = LineIndex.new(new_text)
        new_end = edit.range.start + edit.new_text.bytesize
        input = LibTreeSitter::TSInputEdit.new(
          start_byte: edit.range.start,
          old_end_byte: edit.range.end,
          new_end_byte: new_end,
          start_point: ts_point(index.point(edit.range.start)),
          old_end_point: ts_point(index.point(edit.range.end)),
          new_end_point: ts_point(new_index.point(new_end)),
        )
        LibTreeSitter.ts_tree_edit(raw, pointerof(input))
        text, index = new_text, new_index
      end
      edited = Tree.new(raw, text, index)
      begin
        tree = build(text, index, edited)
        tree.compute_changed_ranges(edited)
        tree
      ensure
        edited.dispose
      end
    end

    private def build(text : String, index : LineIndex, old : Tree?) : Tree
      old_raw = old ? old.to_unsafe : Pointer(LibTreeSitter::TSTree).null
      raw = LibTreeSitter.ts_parser_parse_string(@raw, old_raw, text, text.bytesize)
      # The parser and old tree must outlive the native call; see keep_alive.
      Syntax.keep_alive(self)
      Syntax.keep_alive(old) if old
      raise "tree-sitter parse failed" if raw.null?
      Tree.new(raw, text, index)
    end

    private def ts_point(p : LineCol) : LibTreeSitter::TSPoint
      LibTreeSitter::TSPoint.new(row: p.line, column: p.column)
    end
  end
end
