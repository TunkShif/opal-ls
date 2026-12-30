require "../flow"
require "../text/stable_hash"

module Opal::Types
  # The read-only inputs shared by specializations of one body. No CST,
  # DefMap, type ids, environments or solver worklists survive here.
  class PreparedBody
    getter body : HIR::Body
    getter cfg : Flow::CFG
    getter parent = {} of HIR::ExprId => HIR::ExprId
    getter rank : Array(Int32)
    getter by_rank : Array(Int32)

    def initialize(@body : HIR::Body, flags : Set(String))
      @cfg = Flow::Builder.build(@body, flags)
      @body.exprs.each do |e|
        e.receiver.try { |r| @parent[r] = e.id }
        e.children.each { |c| @parent[c] = e.id }
        e.named_args.each { |(_, v)| @parent[v] = e.id }
        e.block.try { |b| @parent[b] = e.id }
        e.type_ofs.each { |t| @parent[t] = e.id }
      end

      # Reverse postorder over normal and exception edges; unreachable blocks
      # follow in id order (roughly lexical).
      n = @cfg.blocks.size
      @rank = Array(Int32).new(n, -1)
      post = [] of Int32
      seen = Array(Bool).new(n, false)
      # Iterative DFS: {block, next successor index}.
      stack = [{0, 0}]
      seen[0] = true
      while top = stack.last?
        b, i = top
        blk = @cfg.blocks[b]
        succs = blk.succs
        total = succs.size + (blk.handler ? 1 : 0)
        if i < total
          stack[-1] = {b, i + 1}
          s = (i < succs.size ? succs[i] : blk.handler.not_nil!).value
          unless seen[s]
            seen[s] = true
            stack << {s, 0}
          end
        else
          post << b
          stack.pop
        end
      end
      @by_rank = post.reverse
      n.times { |b| @by_rank << b unless seen[b] }
      @by_rank.each_with_index { |b, r| @rank[b] = r }
    end

    # Bounded LRU for summary bodies shared across program views. Large
    # one-off bodies still run normally without displacing the working set.
    class Cache
      MAX_BODIES =  64
      MAX_EXPRS  = 256

      @entries = {} of {FileId, TextRange, UInt64} => PreparedBody
      @flags = Set(String).new
      getter hits = 0
      getter misses = 0

      def initialize(@limit : Int32 = MAX_BODIES)
      end

      def size : Int32
        @entries.size
      end

      def fetch(file : FileId, node : Syntax::Node, flags : Set(String)) : PreparedBody
        unless @limit > 0 && node.kind.method_def? && !node.has_error?
          @misses += 1
          return PreparedBody.new(HIR::LowerBody.lower(node), flags)
        end
        # Macro branches in the CFG depend on the target. Snapshot flags
        # rather than retaining a mutable set owned by a program view.
        unless @flags == flags
          @entries.clear
          @flags = flags.dup
        end
        # Absolute ranges are embedded throughout HIR. Hash the actual
        # lowered text, including synthetic compiler and expanded macro defs,
        # since the original call site alone cannot identify an expansion.
        r = node.range
        bytes = node.tree.text.to_slice[r.start.to_i, r.size.to_i]
        key = {file, r, StableHash.hash(bytes)}
        if hit = @entries.delete(key)
          @hits += 1
          return @entries[key] = hit
        end
        @misses += 1
        body = HIR::LowerBody.lower(node)
        prepared = PreparedBody.new(body, flags)
        if body.exprs.size <= MAX_EXPRS
          @entries.shift if size >= @limit
          @entries[key] = prepared
        end
        prepared
      end

      def evict_file(file : FileId) : Nil
        @entries.reject! { |(fid, _, _), _| fid == file }
      end

      def memory_stats
        {size: size, hits: hits, misses: misses, exprs: @entries.each_value.sum(&.body.exprs.size)}
      end
    end
  end
end
