require "../workspace/vfs"

module Opal::IDE
  record FoldInfo, start_line : UInt32, end_line : UInt32, comment : Bool

  # Purely syntactic editor features over one `FileState` (no `Workspace::Index`
  # or `Semantics::DefMap` required).
  class SyntaxFeatures
    FOLD_KINDS = [
      Syntax::Kind::ModuleDef, Syntax::Kind::ClassDef, Syntax::Kind::StructDef,
      Syntax::Kind::EnumDef, Syntax::Kind::LibDef, Syntax::Kind::MethodDef,
      Syntax::Kind::MacroDef, Syntax::Kind::Block, Syntax::Kind::If, Syntax::Kind::Unless,
      Syntax::Kind::Case, Syntax::Kind::While, Syntax::Kind::Until, Syntax::Kind::Begin,
      Syntax::Kind::ArrayNode, Syntax::Kind::HashNode, Syntax::Kind::MacroIf,
      Syntax::Kind::MacroFor, Syntax::Kind::HeredocBody, Syntax::Kind::AnnotationDef,
      Syntax::Kind::CStructDef, Syntax::Kind::UnionDef,
    ].to_set

    def initialize(@state : FileState)
    end

    def folding_ranges : Array(FoldInfo)
      result = [] of FoldInfo
      comment_start = nil.as(UInt32?)
      comment_end = 0_u32
      flush = -> do
        if (s = comment_start) && comment_end > s
          result << FoldInfo.new(s, comment_end, true)
        end
        comment_start = nil
      end
      @state.tree.root.walk do |node|
        if node.kind.comment?
          first, last = node.lines
          if comment_start && first == comment_end + 1
            comment_end = last
          else
            flush.call
            comment_start, comment_end = first, last
          end
          next false
        end
        if FOLD_KINDS.includes?(node.kind)
          first, last = node.lines
          # Keep the closing `end` visible.
          last -= 1 if node.text.ends_with?("end") && last > first
          result << FoldInfo.new(first, last, false) if last > first
        end
        true
      end
      flush.call
      result
    end

    # Nested ranges from the smallest named node at *offset* outwards.
    def selection_ranges(offset : UInt32) : Array(TextRange)
      node = @state.tree.node_at(offset, offset) || return [] of TextRange
      ranges = [] of TextRange
      cur = node.as(Syntax::Node?)
      while c = cur
        r = c.range
        ranges << r if ranges.empty? || ranges.last != r
        cur = c.parent
      end
      ranges
    end
  end
end
