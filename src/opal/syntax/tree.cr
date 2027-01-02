require "weak_ref"
require "./node"
require "./heredoc"

module Opal::Syntax
  # An immutable parse of one text revision.
  #
  # Owns the native tree, its source text, and the line index used to
  # compute Tree-sitter points. Never mutated after construction (but for
  # the `#macro_branch` cache, which is locked); edits make a new `Tree`
  # (`Parser#reparse`). Sharing across fibers is safe for reads; use
  # `#copy` before handing the tree to another thread.
  class Tree
    @@live_trees = Atomic(Int64).new(0_i64)

    def self.live_count : Int64
      @@live_trees.get
    end

    getter text : String
    getter line_index : LineIndex
    # Byte ranges (in this text) whose structure changed relative to the tree
    # this one was reparsed from; `nil` for a fresh parse.
    getter changed_ranges : Array(TextRange)?
    @raw : LibTreeSitter::TSTree*
    # For a `#macro_branch` tree: the branch body in the outer tree. Weak:
    # the outer tree holds its branch trees, and a cycle of finalizable
    # objects is never collected.
    @host_raw : LibTreeSitter::TSNode? = nil
    @host_tree : WeakRef(Tree)? = nil
    @branches : Hash(UInt32, Tree)? = nil
    @branch_lock = Mutex.new
    @disposed = false

    protected def initialize(@raw, @text, @line_index, @changed_ranges = nil)
      @@live_trees.add(1)
    end

    # Explicitly frees the native Tree-sitter tree (and any cached
    # `#macro_branch` trees) without waiting for GC finalization. Only call
    # on a strictly-owned transient `Tree` with no escaping `Node`s.
    def dispose : Nil
      return if @disposed
      @disposed = true
      @@live_trees.sub(1)
      if branches = @branches
        @branches = nil
        branches.each_value(&.dispose)
      end
      LibTreeSitter.ts_tree_delete(@raw)
      @raw = Pointer(LibTreeSitter::TSTree).null
    end

    def finalize
      return if @disposed
      @disposed = true
      @@live_trees.sub(1)
      LibTreeSitter.ts_tree_delete(@raw)
    end

    def to_unsafe : LibTreeSitter::TSTree*
      @raw
    end

    def root : Node
      Node.new(LibTreeSitter.ts_tree_root_node(@raw), self)
    end

    def has_error? : Bool
      root.has_error?
    end

    # Smallest node spanning `[start, stop)`, like `root.descendant`, but
    # inside a plain `{% if %}` branch (`#macro_branch`) the node comes from
    # the branch's own parse, so features see code instead of one
    # `macro_content`.
    def node_at(start : UInt32, stop : UInt32 = start, *, named : Bool = false) : Node?
      node = root.descendant(start, stop, named: named) || return nil
      return node unless node.kind.macro_content? && start >= node.start_byte && stop <= node.end_byte
      body = node.parent || return node
      branch = macro_branch(body) || return node
      branch.node_at(start, stop, named: named) || node
    end

    # Pre-order walk like `root.walk` (return `false` from the block to
    # skip a node's children), that walks each plain `{% if %}` branch in
    # its own parse (`#macro_branch`) instead of its `macro_content`. A
    # branch's text has no macro nodes, so branches don't nest.
    def walk_code(& : Node -> Bool?) : Nil
      root.walk do |n|
        next false if (yield n) == false
        next true unless n.kind.expressions? && (branch = macro_branch(n))
        branch.root.walk { |m| yield m }
        false
      end
    end

    # A plain branch of a `{% if/unless/elsif/else %}`, parsed as code
    # once and kept: *body* is the branch body (`then` or `else` body)
    # and holds only `macro_content`. Nil for other nodes and for branches
    # with `{{ }}`, `{% for %}` or `{% %}` inside (their text is not the
    # code the compiler sees).
    def macro_branch(body : Node) : Tree?
      # Cheap tests first: `branch_body?` walks to the parent.
      return nil unless body.kind.expressions? && body.named_child(0).try(&.kind.macro_content?)
      return nil unless Syntax.branch_body?(body)
      parts = body.named_children
      return nil if parts.empty? || !parts.all?(&.kind.macro_content?)
      @branch_lock.synchronize do
        branches = @branches ||= {} of UInt32 => Tree
        branches[body.start_byte] ||= begin
          ranges = Tree.unescaped_macro_ranges(@text, parts.map(&.range))
          t = Parser.parse_ranges(@text, ranges, @line_index)
          t.host = body
          t
        end
      end
    end

    # Drops the single escape backslash before `\{%` / `\{{` in *ranges* when
    # statically reparsing macro branch content as regular Crystal code, while
    # preserving original byte offsets. Returns *ranges* unchanged when no
    # escaped macro tags appear.
    def self.unescaped_macro_ranges(text : String, ranges : Array(TextRange)) : Array(TextRange)
      bytes = text.to_slice
      out : Array(TextRange)? = nil
      ranges.each_with_index do |r, idx|
        s = r.start.to_i
        e = Math.min(r.end.to_i, bytes.size)
        seg = s
        i = s
        while i + 2 < bytes.size && i < e
          if bytes[i] == '\\'.ord && bytes[i + 1] == '{'.ord && (bytes[i + 2] == '%'.ord || bytes[i + 2] == '{'.ord)
            unless out
              out = Array(TextRange).new(ranges.size + 2)
              (0...idx).each { |k| out << ranges[k] }
            end
            out << TextRange.new(seg.to_u32, i.to_u32) if i > seg
            seg = i + 1
            i += 3
          else
            i += 1
          end
        end
        if out
          out << TextRange.new(seg.to_u32, e.to_u32) if e > seg
        end
      end
      out || ranges
    end

    # For a `#macro_branch` tree: the branch body in the outer tree (nil
    # once that tree is gone). The root's `Node#parent` is this node, so
    # parent walks leave the branch.
    def host : Node?
      raw = @host_raw || return nil
      tree = @host_tree.try(&.value) || return nil
      Node.new(raw, tree)
    end

    protected def host=(node : Node) : Nil
      @host_raw = node.raw
      @host_tree = WeakRef.new(node.tree)
    end

    # Cheap reference-counted copy, for use on another thread. Branch
    # trees are not copied (they are parsed again on use).
    def copy : Tree
      Tree.new(LibTreeSitter.ts_tree_copy(@raw), @text, @line_index)
    ensure
      Syntax.keep_alive(self)
    end

    # Tree-sitter requires the *edited* old tree here, so this is only called
    # from `Parser#reparse`.
    protected def compute_changed_ranges(edited_old : Tree) : Nil
      ptr = LibTreeSitter.ts_tree_get_changed_ranges(edited_old, @raw, out count)
      @changed_ranges = Array(TextRange).new(count) { |i| TextRange.new(ptr[i].start_byte, ptr[i].end_byte) }
    ensure
      Syntax.free_native(ptr.as(Void*)) if ptr
      Syntax.keep_alive(edited_old)
    end
  end
end
