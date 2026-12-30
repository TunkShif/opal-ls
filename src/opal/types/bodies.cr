require "../hir"
require "../workspace/vfs"
require "../runtime/phase_timer"

module Opal::Types
  # Executable bodies of one file revision, lowered on demand.
  #
  # Owners are `method_def` nodes. Top-level and class-body code outside
  # defs is lowered as one synthetic "file body" per namespace body, so
  # locals in scripts (`x = 1; puts x`) work too.
  class Bodies
    @file_body : HIR::Body? = nil
    @by_range = {} of TextRange => HIR::Body

    def initialize(@state : FileState)
    end

    # Body of the innermost def containing *offset*, else the file body.
    def at(offset : UInt32) : HIR::Body?
      node = owner_node(offset) || return nil
      node.kind.method_def? ? of_def(node) : file_body
    end

    # Body of a specific `method_def` node (O(1) cached by range).
    def of_def(node : Syntax::Node) : HIR::Body
      @by_range[node.range] ||= PhaseTimer.measure_lower { HIR::LowerBody.lower(node) }
    end

    # The file body (top-level code). Not `at(0)`: offset 0 is inside a
    # def that opens the file.
    def file_body : HIR::Body
      @file_body ||= PhaseTimer.measure_lower { HIR::LowerBody.lower(@state.tree.root) }
    end

    def memory_stats
      exprs = 0
      bindings = 0
      count = 0
      if fb = @file_body
        count += 1
        exprs += fb.exprs.size
        bindings += fb.bindings.size
      end
      @by_range.each_value do |body|
        count += 1
        exprs += body.exprs.size
        bindings += body.bindings.size
      end
      {bodies: count, exprs: exprs, bindings: bindings}
    end

    private def owner_node(offset : UInt32) : Syntax::Node?
      node = @state.tree.node_at(offset, offset)
      while n = node
        return n if n.kind.method_def?
        node = n.parent
      end
      @state.tree.root
    end
  end

  # Process-wide bounded LRU cache: one `Bodies` per file revision. Old
  # revisions are dropped when a file is edited.
  class BodyCache
    MAX_FILES = 64

    @entries = {} of FileId => {UInt64, Bodies}
    @max_files : Int32

    def initialize(@max_files : Int32 = MAX_FILES)
    end

    def for(state : FileState) : Bodies
      if (e = @entries.delete(state.id)) && e[0] == state.revision
        @entries[state.id] = e
        return e[1]
      end
      bodies = Bodies.new(state)
      if @max_files > 0
        @entries.shift if @entries.size >= @max_files
        @entries[state.id] = {state.revision, bodies}
      end
      bodies
    end

    def evict(id : FileId) : Nil
      @entries.delete(id)
    end

    def memory_stats
      bodies = 0
      exprs = 0
      bindings = 0
      @entries.each_value do |(_, b)|
        s = b.memory_stats
        bodies += s[:bodies]
        exprs += s[:exprs]
        bindings += s[:bindings]
      end
      {files: @entries.size, bodies: bodies, exprs: exprs, bindings: bindings}
    end
  end
end
