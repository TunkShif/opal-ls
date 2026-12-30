require "../runtime/cooperative"
require "../text/stable_hash"
require "./ty"
require "./prepared_body"

module Opal::Types
  # Reason a summary or body inference did not run to full completion.
  enum IncompleteReason
    DepthBudget
    TotalBudget
    ShapeBudget
    SccIterCap
    SccSizeCap
    SccBudgetCap
    DataflowBudget
  end

  # Whether a summary computation, SCC fixpoint, or body inference completed
  # cleanly or was tainted by a budget cut / unconverged cycle. Tracked
  # independently of `TyId` so incomplete results are never committed to
  # reusable caches.
  struct CompletionStatus
    getter reason : IncompleteReason?

    COMPLETE = new(nil)

    def initialize(@reason : IncompleteReason? = nil)
    end

    def complete? : Bool
      @reason.nil?
    end

    def incomplete? : Bool
      !@reason.nil?
    end

    def self.incomplete(reason : IncompleteReason) : self
      new(reason)
    end

    def merge(other : CompletionStatus) : CompletionStatus
      incomplete? ? self : other
    end
  end

  # On-demand method summaries.
  #
  # The summary of a def for one call shape — (def, self type, argument
  # types) — is the result of inferring the def's body with its
  # unrestricted parameters bound to the argument types: the joined return
  # type and the joined type of each `yield` argument.
  #
  # Summaries are computed when a call needs them and cached for the
  # lifetime of the TypeTable (one DefMap generation). Strongly connected
  # components (direct or mutual recursion) are discovered on the fly via
  # Tarjan SCCs and iterated to a fixed point (`MAX_SCC_ITERS` sweeps over
  # dirty members) before committing all converged cycle members together to
  # `@cache`. Budgets bound nesting depth, SCC size, and total work per scope.
  #
  # # Invalidation
  #
  # A def's summary is keyed on the text of the def itself (its
  # fingerprint), not on the file revision, so editing another def in the
  # same file keeps it. What a summary read besides its own body — the
  # summaries of the defs it calls — is recorded as it is computed
  # (`@reads`), with the reverse edges in `@dependents`. `#invalidate_file`
  # compares each held def's fingerprint with the file's current text and
  # drops the summaries of changed defs together with every summary that
  # read one, transitively.
  class Summaries
    # *with_self*: the receiver of `with x yield` (the block's implicit
    # `self` for calls without a receiver), if any.
    record Summary, returns : TyId, yields : Array(TyId), with_self : TyId? = nil

    # (file, item object id, def fingerprint, fact key, self type, argument
    # types). Keying by `Item#object_id` keeps shifted defs cached across
    # edits when `Item#move_to` updates their ranges in place. The fact key
    # tells apart items that share a location: the members one `{% for %}`
    # generates, and the two overloads of one `delegate`. Other items
    # (source, macro) all use 0; facts use their index + 1 (`Item#fact_key`).
    #
    # The fingerprint is the def's own text (`#def_hash`), not the file
    # revision: a body edit elsewhere in the file keeps this summary.
    alias Key = {Int32, UInt64, UInt64, UInt32, Int32, Array(Int32)}

    # Macro-expansion summaries: (expansion text hash, namespace, self
    # type, caller-local types, caller file). The text is what recursion
    # keys on — a macro expanding to a call of itself (`r(x)` → `r(x)`)
    # cuts to Pending, a growing one (`g([x])` → `g([[x]])`) hits
    # MAX_DEPTH. The file is part of the key because a public wrapper can
    # expand to a top-level `private macro` that differs per file.
    alias EKey = {UInt64, Int32, Int32, Array(Int32), Int32}

    # Summary of a class-level or def-body ivar/cvar initializer expression
    # (`@x = expr`, untyped accessor/record defaults, `Origin::Assigned`).
    # Keyed separately from defs so generated accessors, multi-target
    # assignments, and macro-expanded sites sharing `range.start` do not collide.
    private record InitKey, file : Int32, start : UInt32, name_start : UInt32, fact_key : UInt32, rev : UInt64, self_t : Int32, body : Bool

    alias AnyKey = Key | EKey | InitKey
    alias ShapeKey = { {Int32, UInt64, UInt32}, Int32 }

    # One thing a summary read: the def at `{file, item.object_id}`, the
    # whole file when id is `WHOLE_FILE` (macro expansions and initializer
    # expressions may read anything the file declares), or a called method
    # name when file is `CALL_NAME_FILE` (in-place def additions/edits/removals).
    # Public because `Typing` keeps the read set of each cached body result
    # (`#open_scope`).
    alias Read = {Int32, UInt64}
    private WHOLE_FILE     = UInt64::MAX
    private CALL_NAME_FILE = -1_i32

    # Nesting depth of summaries being computed at once. Results are
    # cached, so depth bounds stack use rather than total work.
    MAX_DEPTH = 12
    # Defs summarised per scope before giving up (protects against
    # pathological fan-out in big files; cached entries are free).
    MAX_TOTAL = 20_000
    # Call shapes (argument types, block value) kept per def and receiver;
    # further shapes widen megamorphic positions into a bounded fallback set.
    MAX_SHAPES          =   16
    MAX_FALLBACK_SHAPES =    4
    MAX_YIELD_INFO      = 8192
    # Maximum fixed-point sweeps and members per Tarjan SCC.
    MAX_SCC_ITERS =   4
    MAX_SCC_SIZE  = 256
    # Bound on the non-authoritative incomplete memo table.
    MAX_INCOMPLETE_MEMO = 4096

    # Cached CST yield analysis of one def: whether it yields at all, whether
    # any `yield` expression's value is read (vs statement-only `yield` in
    # `each`/`times`/`tap`), and whether it uses `with x yield`.
    record YieldInfo, has_yield : Bool, value_used : Bool, with_recv : Bool

    private struct IncompleteMemo
      getter min_depth : Int32
      getter remaining_total : Int32
      getter value : Summary
      getter status : CompletionStatus
      getter deps : Set(AnyKey)

      def initialize(@min_depth, @remaining_total, @value, @status, @deps)
      end
    end

    private class SccNode
      getter key : AnyKey
      getter compute_fn : Proc(Summary?)
      property value : Summary
      property version : Int32
      property reads : Set(Read)
      property scc_deps : Hash(AnyKey, Int32)
      property inc_deps : Set(AnyKey)
      getter item : Items::Item?
      property lowlink : Int32
      property eval_depth : Int32
      getter entry_remaining_total : Int32
      property status : CompletionStatus

      def initialize(
        @key : AnyKey,
        @compute_fn : Proc(Summary?),
        @value : Summary,
        @version : Int32,
        @reads : Set(Read),
        @scc_deps : Hash(AnyKey, Int32),
        @inc_deps : Set(AnyKey),
        @item : Items::Item?,
        @lowlink : Int32,
        @eval_depth : Int32,
        @entry_remaining_total : Int32,
        @status : CompletionStatus = CompletionStatus::COMPLETE,
      )
      end
    end

    getter prepared_bodies : PreparedBody::Cache
    getter computed = 0
    getter hits = 0
    # Completed cache hits served from `@cache`.
    getter completed_hits = 0
    # Provisional SCC hits served from `@working` (matches `cut_hits`).
    getter provisional_hits = 0
    # Summaries left uncomputed due to budget cut (retained for stats compatibility).
    getter uncached = 0
    # Summaries dropped by `#invalidate_file`.
    getter invalidated = 0
    # Provisional SCC hits served from `@working` during discovery/fixpoint.
    getter cut_hits = 0
    # Non-root SCC members staged for fixed-point solving.
    getter cut_stored = 0
    # Dirty-member re-evaluations performed inside SCC fixed-point sweeps.
    getter scc_iterations = 0
    # Budget cuts by cause.
    getter depth_cuts = 0
    getter total_cuts = 0
    # Calls redirected to a coarser shape at `MAX_SHAPES`.
    getter shape_fallbacks = 0
    # Union-argument Cartesian expansions truncated at `CallResolver::MAX_COMBOS`.
    getter combo_truncations = 0
    # SCC solver exits by termination reason.
    getter scc_exits_converged = 0
    getter scc_exits_iter_capped = 0
    getter scc_exits_size_capped = 0
    getter scc_exits_budget_capped = 0
    getter scc_exits_merged = 0
    @cache = {} of AnyKey => Summary

    def size : Int32
      @cache.size
    end

    def note_combo_truncation : Nil
      @combo_truncations += 1
    end

    def max_shape_bucket_size : Int32
      primary = @shapes.each_value.max_of?(&.size) || 0
      fallback = @fallback_shapes.each_value.max_of?(&.size) || 0
      Math.max(primary, fallback)
    end

    def solver_stats
      {
        computed:                @computed,
        hits:                    @hits,
        completed_hits:          @completed_hits,
        provisional_hits:        @provisional_hits,
        uncached:                @uncached,
        invalidated:             @invalidated,
        depth_cuts:              @depth_cuts,
        total_cuts:              @total_cuts,
        shape_fallbacks:         @shape_fallbacks,
        combo_truncations:       @combo_truncations,
        scc_iterations:          @scc_iterations,
        scc_exits_converged:     @scc_exits_converged,
        scc_exits_iter_capped:   @scc_exits_iter_capped,
        scc_exits_size_capped:   @scc_exits_size_capped,
        scc_exits_budget_capped: @scc_exits_budget_capped,
        scc_exits_merged:        @scc_exits_merged,
      }
    end

    # Tarjan SCC discovery stack and per-frame metadata.
    @stack = [] of AnyKey
    @index_of = {} of AnyKey => Int32
    @lowlink = [] of Int32
    # Distinct live call shapes per (file, item object_id, fact_key, self_t).
    # Maintained as a Set of live Keys and cleaned in `#drop_key` so repeated
    # edits never leak toward `MAX_SHAPES`.
    @shapes = {} of ShapeKey => Set(Key)
    # Widened fallback shapes past `MAX_SHAPES`, strictly bounded at
    # `MAX_FALLBACK_SHAPES` per shape_key so fallback buckets never grow
    # unboundedly.
    @fallback_shapes = {} of ShapeKey => Set(Key)
    # Cached keys indexed by FileId so `#invalidate_file` touches only the
    # edited file instead of scanning the entire `@cache`.
    @file_keys = {} of Int32 => Set(AnyKey)
    # Shared CST yield analysis cache across `Infer` runs on this `Typing`.
    @yield_info_cache = {} of Int32 => Hash({UInt64, UInt32, UInt64}, YieldInfo)
    @yield_info_count = 0
    @depth = 0
    @call_computed = 0

    # What each cached summary read, transitively: a summary read while
    # computing another is part of its reader's set, so one edit reaches
    # every summary that used it.
    @reads = {} of AnyKey => Set(Read)
    # Reverse of `@reads`: the summaries that read each entry.
    @dependents = {} of Read => Set(AnyKey)
    # `Items::Item` for each cached def key, so `#invalidate_file` reads its
    # current (possibly shifted) range after `Item#move_to`.
    @items = {} of Key => Items::Item
    # Read sets, intra-SCC dependency versions, incomplete dependency keys,
    # and completion statuses of the summaries currently being computed.
    @frames = [] of Set(Read)
    @scc_dep_frames = [] of Hash(AnyKey, Int32)
    @inc_dep_frames = [] of Set(AnyKey)
    @status_frames = [] of CompletionStatus
    @scc_members = [] of SccNode
    @working = {} of AnyKey => SccNode
    # Read sets and completion statuses of callers of `#open_scope` (one body
    # inference), so `Typing` can drop stale results and avoid caching tainted ones.
    @scopes = [] of Set(Read)
    @scope_statuses = [] of CompletionStatus
    # Non-authoritative memo of incomplete/budget-cut summaries. Never exposed
    # as `@cache` (`#size`) and never returned as `Complete` (hits always
    # propagate `Incomplete` to the caller). Reused only when the current call
    # has no more remaining depth/work budget than the failed attempt, and
    # transitively evicted via `@incomplete_rev` whenever any incomplete
    # dependency commits to `@cache` (or on any file invalidation).
    @incomplete_memo = {} of AnyKey => IncompleteMemo
    @incomplete_rev = {} of AnyKey => Set(AnyKey)

    # Current revision of a file (open buffers change without a DefMap
    # rebuild when only bodies are edited).
    alias RevisionOf = Proc(FileId, UInt64)
    property revision_of : RevisionOf? = nil

    # Text fingerprint of *range* in *file* at *rev*: what a def's summary
    # is keyed on. Nil when the range is not plain text of the file (a
    # compiler fact's range is not), so the revision is used instead.
    alias FingerprintOf = Proc(FileId, UInt64, TextRange, UInt64?)
    property fingerprint_of : FingerprintOf? = nil

    def initialize(
      @table : TypeTable,
      @max_depth : Int32 = MAX_DEPTH,
      @max_total : Int32 = MAX_TOTAL,
      @max_shapes : Int32 = MAX_SHAPES,
      @max_scc_iters : Int32 = MAX_SCC_ITERS,
      @max_scc_size : Int32 = MAX_SCC_SIZE,
      @prepared_bodies : PreparedBody::Cache = PreparedBody::Cache.new,
    )
    end

    def unknown_summary : Summary
      Summary.new(@table.unknown, [] of TyId)
    end

    def yield_info(site : Semantics::Site, & : -> YieldInfo) : YieldInfo
      fid = site.file.value.to_i32
      k = {site.item.object_id, site.item.fact_key, def_hash(site)}
      if cached = @yield_info_cache[fid]?.try(&.[k]?)
        return cached
      end
      info = yield
      if @yield_info_count >= MAX_YIELD_INFO
        @yield_info_cache.clear
        @yield_info_count = 0
      end
      @yield_info_count += 1
      (@yield_info_cache[fid] ||= {} of {UInt64, UInt32, UInt64} => YieldInfo)[k] = info
    end

    # Defaults must never alias a supplied Unknown, even after widening.
    OMITTED_ARG = -1_i32

    # One slot per parameter followed by the optional observed block value.
    # Both yield and return queries consume the same specialization.
    def get(
      site : Semantics::Site,
      self_t : TyId,
      args : Array(TyId),
      *,
      omitted : Array(Int32)? = nil,
      has_block_slot : Bool = false,
      &block : (Array(TyId), Array(Int32)?) -> Summary?
    ) : Summary
      def_key = {site.file.value.to_i32, site.item.object_id, def_hash(site), site.item.fact_key}
      omitted = nil if omitted.try(&.empty?)
      args = [] of TyId if !has_block_slot && !omitted && args.all? { |a| @table.unknown?(a) }
      shape_key = { {def_key[0], def_key[1], def_key[3]}, self_t.value }
      k = key(def_key, self_t, args, omitted)
      fallback = false
      if !args.empty? && (bucket = @shapes[shape_key]?) && bucket.size >= @max_shapes && !bucket.includes?(k)
        @shape_fallbacks += 1
        args = widen_megamorphic(bucket, args, has_block_slot)
        args = [] of TyId if !has_block_slot && !omitted && args.all? { |a| @table.unknown?(a) }
        k = key(def_key, self_t, args, omitted)
        fallback = !args.empty? && !bucket.includes?(k)
        if fallback && (fb = @fallback_shapes[shape_key]?) && fb.size >= MAX_FALLBACK_SHAPES && !fb.includes?(k)
          # A new omission mask cannot safely reuse a different default path.
          @uncached += 1
          note_read(k)
          note_incomplete_reason(IncompleteReason::ShapeBudget)
          return unknown_summary
        end
      end
      compute(k, item: site.item, shape_key: args.empty? ? nil : shape_key, fallback: fallback) do
        block.call(args, omitted)
      end
    end

    # Only retain a position when this call agrees with every observed
    # value. A yield probe without a block slot supplies no evidence about
    # the block return. Keep widened block slots explicitly Unknown because
    # an absent slot makes yield Pending and can turn conditional yields Nil.
    private def widen_megamorphic(bucket : Set(Key), args : Array(TyId), has_block_slot : Bool) : Array(TyId)
      args.map_with_index do |arg, i|
        next arg if @table.unknown?(arg)
        observed = false
        same = bucket.all? do |previous|
          if value = previous[5][i]?
            observed = true
            value == arg.value
          else
            has_block_slot && i == args.size - 1
          end
        end
        observed && same ? arg : @table.unknown
      end
    end

    # Fingerprint of the def at *site*: its own text, or the file revision
    # when the range is not text of the file (compiler facts, synthesized
    # defs).
    private def def_hash(site : Semantics::Site) : UInt64
      rev = @revision_of.try(&.call(site.file)) || 0_u64
      if fp = @fingerprint_of
        return fp.call(site.file, rev, site.item.range) || rev
      end
      rev
    end

    # Summary of a macro expansion typed as a synthetic def (see
    # `Infer#type_expansion`). Same cache, SCC fixed point and budget logic
    # as `get`, keyed by the expansion itself.
    def expansion(text_hash : UInt64, ns : Int32, self_t : TyId, args : Array(TyId), file_id : Int32 = -1, &block : -> Summary?) : Summary
      compute({text_hash, ns, self_t.value, args.map(&.value), file_id}) { block.call }
    end

    # Summary of a class-level ivar/cvar initializer expression (`@x = expr`,
    # untyped accessor/record defaults). Keyed separately from defs so
    # generated accessors sharing `range.start` do not collide, and solved
    # via the same Tarjan SCC engine.
    def ivar_init(site : Semantics::Site, self_t : TyId, *, body = false, &block : -> Summary?) : Summary
      rev = @revision_of.try(&.call(site.file)) || 0_u64
      compute(InitKey.new(site.file.value.to_i32, site.item.range.start, site.item.name_range.start, site.item.fact_key, rev, self_t.value, body)) { block.call }
    end

    # Drops the summaries of the defs of *file* whose text changed (or whose
    # items were removed in place), summaries whose called method names
    # were modified in place, and every summary that read one of them,
    # transitively. Call after `Index#update` so unchanged shifted defs keep
    # their summaries. Returns every read it dropped, so a caller holding a
    # result built from those summaries (`Typing#@results`) can drop it too.
    def invalidate_file(
      file : FileId,
      removed_items : Enumerable(UInt64)? = nil,
      changed_names : Enumerable(String)? = nil,
    ) : Set(Read)
      fid = file.value.to_i32
      rev = @revision_of.try(&.call(file)) || 0_u64
      removed_set = removed_items.try(&.to_set)
      seeds = Set(Read).new
      gone = [] of AnyKey
      if file_entries = @file_keys[fid]?
        file_entries.each do |k|
          case k
          when Key
            if removed_set && removed_set.includes?(k[1])
              gone << k
              seeds << {fid, k[1]}
              next
            end
            item = @items[k]?
            fresh = item.try { |it| @fingerprint_of.try(&.call(file, rev, it.range)) }
            if item.nil? || fresh.nil? || fresh != k[2]
              # A keyed entry whose text changed can never be hit again: drop
              # it, and drop every summary that read it.
              gone << k
              seeds << {fid, k[1]}
            end
          when InitKey, EKey
            gone << k
          end
        end
      end
      if entries = @yield_info_cache.delete(fid)
        @yield_info_count -= entries.size
      end
      removed_items.try &.each do |oid|
        r = {fid, oid}
        seeds << r if @dependents.has_key?(r)
      end
      changed_names.try &.each do |name|
        seeds << {CALL_NAME_FILE, StableHash.hash(name)}
        seeds << {CALL_NAME_FILE, StableHash.hash("new")} if name == "initialize"
      end
      # Expansions and initializers may read anything the file declares, so
      # every summary that read this file as a whole is stale too.
      seeds << {fid, WHOLE_FILE} if @dependents.has_key?({fid, WHOLE_FILE})
      clear_incomplete_memo
      queue = Deque(Read).new
      seeds.each { |r| queue << r }
      gone.each { |k| drop_key(k, queue) }
      drain(queue)
    end

    # Runs one body inference and returns `{result, reads, completion_status}`.
    # A caller that caches the result keeps `reads` for invalidation and skips
    # caching when `completion_status.incomplete?`.
    def open_scope(& : -> T) : {T, Set(Read), CompletionStatus} forall T
      outermost = @scopes.empty? && @stack.empty?
      @call_computed = 0 if outermost
      scope = Set(Read).new
      @scopes << scope
      @scope_statuses << CompletionStatus::COMPLETE
      status = CompletionStatus::COMPLETE
      begin
        result = yield
      ensure
        @scopes.pop
        status = @scope_statuses.pop
        if status.incomplete? && !@scope_statuses.empty?
          @scope_statuses[-1] = @scope_statuses[-1].merge(status)
        end
      end
      {result, scope, status}
    end

    # Marks the innermost active summary frame or body scope as incomplete.
    def note_incomplete_reason(reason : IncompleteReason) : Nil
      note_incomplete(CompletionStatus.incomplete(reason))
    end

    private def note_incomplete(status : CompletionStatus) : Nil
      return unless status.incomplete?
      if !@status_frames.empty?
        @status_frames[-1] = @status_frames[-1].merge(status)
      elsif !@scope_statuses.empty?
        @scope_statuses[-1] = @scope_statuses[-1].merge(status)
      end
    end

    # Records that the active summary or body inference looked up calls named
    # *name* so in-place def additions, signature edits, or removals can
    # invalidate affected callers without dropping unrelated caches.
    def note_call_name(name : String) : Nil
      reader = @frames.last? || @scopes.last?
      return unless reader
      reader << {CALL_NAME_FILE, StableHash.hash(name)}
    end

    private def note_incomplete_dep(k : AnyKey) : Nil
      @inc_dep_frames.last?.try { |s| s << k }
    end

    private def clear_incomplete_memo : Nil
      @incomplete_memo.clear
      @incomplete_rev.clear
    end

    private def unlink_incomplete_memo(k : AnyKey) : Nil
      if old = @incomplete_memo.delete(k)
        old.deps.each do |dep|
          if set = @incomplete_rev[dep]?
            set.delete(k)
            @incomplete_rev.delete(dep) if set.empty?
          end
        end
      end
    end

    private def record_incomplete_memo(
      k : AnyKey,
      depth : Int32,
      remaining_total : Int32,
      val : Summary,
      status : CompletionStatus,
      deps : Set(AnyKey),
    ) : Nil
      return if @cache.has_key?(k)
      clear_incomplete_memo if @incomplete_memo.size >= MAX_INCOMPLETE_MEMO
      reason = status.reason
      min_depth = reason.try(&.depth_budget?) ? depth : 0
      if prev = @incomplete_memo[k]?
        if prev.status.reason == reason && prev.min_depth <= min_depth && prev.remaining_total >= remaining_total
          return
        end
        unlink_incomplete_memo(k)
      end
      deps.delete(k)
      @incomplete_memo[k] = IncompleteMemo.new(min_depth, remaining_total, val, status, deps)
      deps.each do |dep|
        (@incomplete_rev[dep] ||= Set(AnyKey).new) << k
      end
    end

    private def evict_incomplete_dependents(seed : AnyKey) : Nil
      return if @incomplete_memo.empty? && @incomplete_rev.empty?
      queue = Deque(AnyKey).new
      queue << seed
      seen = Set(AnyKey).new
      while k = queue.shift?
        next unless seen.add?(k)
        unlink_incomplete_memo(k)
        if dependents = @incomplete_rev.delete(k)
          dependents.each { |dep| queue << dep }
        end
      end
    end

    # Cached, Tarjan-SCC fixed-point, budgeted summary computation shared by
    # `get` (def shapes), `expansion` (macro expansion texts), and `ivar_init`.
    private def compute(
      k : AnyKey,
      *,
      item : Items::Item? = nil,
      shape_key : ShapeKey? = nil,
      fallback : Bool = false,
      &block : -> Summary?
    ) : Summary
      Cooperative.checkpoint
      outermost_compute = @stack.empty? && @scopes.empty?
      @call_computed = 0 if outermost_compute
      if cached = @cache[k]?
        @completed_hits += 1
        @hits += 1
        note_read(k)
        return cached
      end
      # Active/provisional SCC hit: return the node's current provisional value
      # (Pending on initial visit, converged value after earlier passes) and
      # update Tarjan lowlink + intra-SCC dependency version.
      if w = @working[k]?
        unless @lowlink.empty?
          @lowlink[-1] = Math.min(@lowlink[-1], @index_of[k]? || w.lowlink)
        end
        note_scc_dep(k, w.version)
        note_read(k)
        @provisional_hits += 1
        @cut_hits += 1
        @hits += 1
        return w.value
      end
      if memo = @incomplete_memo[k]?
        cur_rem = @max_total - @call_computed
        can_reuse = if memo.status.reason.try(&.depth_budget?)
                      @depth >= memo.min_depth
                    else
                      cur_rem <= memo.remaining_total
                    end
        if can_reuse
          note_incomplete(memo.status)
          note_incomplete_dep(k)
          note_read(k)
          return memo.value
        end
      end
      if @depth >= @max_depth
        @depth_cuts += 1
        @uncached += 1
        status = CompletionStatus.incomplete(IncompleteReason::DepthBudget)
        note_incomplete(status)
        note_incomplete_dep(k)
        note_read(k)
        return unknown_summary
      end
      if @call_computed >= @max_total
        @total_cuts += 1
        @uncached += 1
        status = CompletionStatus.incomplete(IncompleteReason::TotalBudget)
        note_incomplete(status)
        note_incomplete_dep(k)
        note_read(k)
        return unknown_summary
      end

      level = @stack.size
      entry_depth = @depth
      entry_rem = @max_total - @call_computed
      scc_base = @scc_members.size
      pending = Summary.new(@table.pending, [] of TyId)
      node = SccNode.new(k, block, pending, 0, Set(Read).new, ({} of AnyKey => Int32), Set(AnyKey).new, item, level, entry_depth, entry_rem)
      @working[k] = node
      if sk = shape_key
        shapes = fallback ? @fallback_shapes : @shapes
        (shapes[sk] ||= Set(Key).new) << k if k.is_a?(Key)
      end

      @stack << k
      @index_of[k] = level
      @lowlink << level
      @depth += 1
      @computed += 1
      @call_computed += 1
      frame = Set(Read).new
      dep_frame = {} of AnyKey => Int32
      inc_frame = Set(AnyKey).new
      @frames << frame
      @scc_dep_frames << dep_frame
      @inc_dep_frames << inc_frame
      @status_frames << CompletionStatus::COMPLETE
      pushed_frames = true
      aborted = false

      begin
        result = block.call || unknown_summary
        @frames.pop
        @scc_dep_frames.pop
        @inc_dep_frames.pop
        frame_status = @status_frames.pop
        pushed_frames = false

        if result != pending
          node.value = result
          node.version = 1
        end
        node.reads = frame
        node.scc_deps = dep_frame
        node.inc_deps = inc_frame
        node.status = frame_status
        my_low = @lowlink[-1]
        node.lowlink = my_low

        if my_low == level
          if @scc_members.size == scc_base && dep_frame.empty?
            if frame_status.complete?
              commit_node(node)
            else
              node.value = sanitize_pending(node.value)
              rollback_node(node)
              @uncached += 1
              record_incomplete_memo(node.key, node.eval_depth, node.entry_remaining_total, node.value, frame_status, node.inc_deps)
              note_incomplete_dep(node.key)
              note_incomplete(frame_status)
            end
          else
            scc = @scc_members.pop(@scc_members.size - scc_base)
            scc << node
            unless solve_scc(scc, level, scc_base)
              cur_low = @lowlink[-1]
              scc.each do |m|
                m.lowlink = cur_low
                @scc_members << m
              end
              @cut_stored += scc.size
              @lowlink[-2] = Math.min(@lowlink[-2], cur_low) if @lowlink.size >= 2
            end
          end
        else
          @scc_members << node
          @cut_stored += 1
          @lowlink[-2] = Math.min(@lowlink[-2], my_low) if @lowlink.size >= 2
        end
      rescue ex : Cooperative::Abort
        aborted = true
        raise ex
      ensure
        if pushed_frames
          @frames.pop
          @scc_dep_frames.pop
          @inc_dep_frames.pop
          @status_frames.pop
        end
        @depth -= 1
        @stack.pop
        @index_of.delete(k)
        @lowlink.pop
        rollback_scc(scc_base, node) if aborted
      end

      note_read(k)
      if w_after = @working[k]?
        note_scc_dep(k, w_after.version)
      end
      node.value
    end

    # Runs a monotone dirty-worklist fixed point over an identified SCC at
    # *root_level* using intra-SCC reverse dependency edges. Returns `false`
    # if a re-evaluation discovers a new back-edge above *root_level* (meaning
    # the SCC must merge into that outer ancestor's SCC).
    #
    # Commits members to `@cache` ONLY when every member is clean (`!node_dirty?`)
    # and complete while still in `@working`; otherwise rolls back all members
    # without caching and propagates `Incomplete`.
    private def solve_scc(scc : Array(SccNode), root_level : Int32, scc_base : Int32) : Bool
      scc.each { |m| m.lowlink = root_level }
      rev_deps = {} of AnyKey => Array(SccNode)
      worklist = Deque(SccNode).new
      in_queue = Set(AnyKey).new

      scc.each do |m|
        register_scc_deps(m, rev_deps)
        if node_dirty?(m)
          worklist << m if in_queue.add?(m.key)
        end
      end

      evals = 0
      max_evals = Math.min(scc.size, @max_scc_size) * @max_scc_iters
      while scc.size <= @max_scc_size && @call_computed < @max_total && evals < max_evals && (m = worklist.shift?)
        in_queue.delete(m.key)
        next unless node_dirty?(m)

        evals += 1
        frame = Set(Read).new
        dep_frame = {} of AnyKey => Int32
        inc_frame = Set(AnyKey).new
        @frames << frame
        @scc_dep_frames << dep_frame
        @inc_dep_frames << inc_frame
        @status_frames << CompletionStatus::COMPLETE
        @computed += 1
        @call_computed += 1
        @scc_iterations += 1
        iter_status = CompletionStatus::COMPLETE
        new_val = begin
          m.compute_fn.call || unknown_summary
        rescue ex : Cooperative::Abort
          while @scc_members.size > scc_base
            rollback_node(@scc_members.pop)
          end
          rollback_nodes(scc)
          raise ex
        ensure
          @frames.pop
          @scc_dep_frames.pop
          @inc_dep_frames.pop
          iter_status = @status_frames.pop
        end

        while @scc_members.size > scc_base
          absorbed = @scc_members.pop
          absorbed.lowlink = root_level
          scc << absorbed
          register_scc_deps(absorbed, rev_deps)
          if node_dirty?(absorbed) && in_queue.add?(absorbed.key)
            worklist << absorbed
          end
          max_evals = Math.min(scc.size, @max_scc_size) * @max_scc_iters
        end

        joined = join_summary(m.value, new_val)
        changed = joined != m.value
        if changed
          m.value = joined
          m.version += 1
        end
        m.reads = frame
        m.scc_deps = dep_frame
        m.inc_deps = inc_frame
        m.eval_depth = Math.min(m.eval_depth, root_level)
        m.status = iter_status
        register_scc_deps(m, rev_deps)

        if @lowlink[-1] < root_level
          @scc_exits_merged += 1
          return false
        end

        if changed
          if dependents = rev_deps[m.key]?
            dependents.each do |dep_node|
              if node_dirty?(dep_node) && in_queue.add?(dep_node.key)
                worklist << dep_node
              end
            end
          end
        end
      end

      still_dirty = scc.any? { |m| node_dirty?(m) }
      incomplete_node = scc.find(&.status.incomplete?)
      size_capped = scc.size > @max_scc_size
      budget_capped = @call_computed >= @max_total

      if !still_dirty && incomplete_node.nil? && !size_capped
        @scc_exits_converged += 1
        scc.each { |m| commit_node(m) }
        return true
      end

      reason = if budget_capped
                 @scc_exits_budget_capped += 1
                 IncompleteReason::SccBudgetCap
               elsif size_capped
                 @scc_exits_size_capped += 1
                 IncompleteReason::SccSizeCap
               elsif still_dirty
                 @scc_exits_iter_capped += 1
                 IncompleteReason::SccIterCap
               else
                 @scc_exits_converged += 1
                 incomplete_node.not_nil!.status.reason.not_nil!
               end

      status = CompletionStatus.incomplete(reason)
      root_node = scc.last
      scc.each do |m|
        m.value = sanitize_pending(m.value)
        deps = Set(AnyKey).new
        m.inc_deps.each { |d| deps << d }
        m.scc_deps.each_key { |d| deps << d }
        if m.same?(root_node)
          scc.each { |other| deps << other.key unless other.same?(m) }
        else
          deps << root_node.key
        end
        record_incomplete_memo(m.key, m.eval_depth, m.entry_remaining_total, m.value, status, deps)
      end
      rollback_nodes(scc)
      @uncached += scc.size
      note_incomplete_dep(root_node.key)
      note_incomplete(status)
      true
    end

    private def register_scc_deps(node : SccNode, rev_deps : Hash(AnyKey, Array(SccNode))) : Nil
      node.scc_deps.each_key do |dep_k|
        list = (rev_deps[dep_k] ||= [] of SccNode)
        list << node unless list.any?(&.same?(node))
      end
    end

    private def join_summary(prev : Summary, cur : Summary) : Summary
      return cur if prev.returns == @table.pending && prev.yields.empty? && prev.with_self.nil?
      ret = join_ty(prev.returns, cur.returns)
      max_y = Math.max(prev.yields.size, cur.yields.size)
      yields = if max_y == 0
                 prev.yields
               else
                 Array(TyId).new(max_y) do |i|
                   a = prev.yields[i]?
                   b = cur.yields[i]?
                   if a && b
                     join_ty(a, b)
                   else
                     a || b.not_nil!
                   end
                 end
               end
      ws = if (pw = prev.with_self) && (cw = cur.with_self)
             join_ty(pw, cw)
           else
             pw || cur.with_self
           end
      Summary.new(ret, yields, ws)
    end

    private def join_ty(a : TyId, b : TyId) : TyId
      return a if a == b
      u = @table.union(a, b)
      @table.member_count(u) > Infer::MAX_UNION ? @table.unknown : u
    end

    private def sanitize_pending(s : Summary) : Summary
      ret = replace_pending(s.returns)
      ws = s.with_self.try { |w| w == @table.pending ? nil : replace_pending(w) }
      has_pending_yield = s.yields.any? { |y| contains_pending?(y) }
      return s if ret == s.returns && ws == s.with_self && !has_pending_yield
      yields = has_pending_yield ? s.yields.map { |y| replace_pending(y) } : s.yields
      Summary.new(ret, yields, ws)
    end

    private def contains_pending?(id : TyId) : Bool
      t = @table[id]
      return true if t.kind.pending?
      t.args.any? { |a| contains_pending?(a) }
    end

    private def replace_pending(id : TyId) : TyId
      return id unless contains_pending?(id)
      t = @table[id]
      case t.kind
      when .pending?
        @table.unknown
      when .named?
        @table.named(t.def_id.not_nil!, t.args.map { |a| replace_pending(a) })
      when .union?
        @table.union(t.args.map { |a| replace_pending(a) })
      when .tuple?
        @table.tuple(t.args.map { |a| replace_pending(a) })
      when .named_tuple?
        @table.named_tuple(t.names, t.args.map { |a| replace_pending(a) })
      when .proc?
        mapped = t.args.map { |a| replace_pending(a) }
        @table.proc(mapped[0...-1], mapped.last)
      when .metaclass?
        @table.metaclass(replace_pending(t.args[0]))
      else
        id
      end
    end

    private def node_dirty?(node : SccNode) : Bool
      node.scc_deps.any? do |dep_k, seen_ver|
        @working[dep_k]?.try { |w| w.version != seen_ver } || false
      end
    end

    private def note_scc_dep(k : AnyKey, version : Int32) : Nil
      df = @scc_dep_frames.last? || return
      if existing = df[k]?
        df[k] = version if version < existing
      else
        df[k] = version
      end
    end

    private def commit_node(node : SccNode) : Nil
      @working.delete(node.key)
      node.value = sanitize_pending(node.value)
      @cache[node.key] = node.value
      if fid = file_id_of(node.key)
        (@file_keys[fid] ||= Set(AnyKey).new) << node.key
      end
      if (k = node.key).is_a?(Key) && (it = node.item)
        @items[k] = it
      end
      record(node.key, node.reads)
      evict_incomplete_dependents(node.key)
    end

    private def file_id_of(k : AnyKey) : Int32?
      case k
      when Key     then k[0]
      when InitKey then k.file
      when EKey    then k[4] >= 0 ? k[4] : nil
      end
    end

    private def rollback_node(node : SccNode) : Nil
      return unless @working.delete(node.key)
      drop_key_metadata(node.key) unless @cache.has_key?(node.key)
    end

    private def rollback_nodes(nodes : Array(SccNode)) : Nil
      nodes.each { |n| rollback_node(n) }
    end

    private def rollback_scc(scc_base : Int32, node : SccNode) : Nil
      while @scc_members.size > scc_base
        rollback_node(@scc_members.pop)
      end
      rollback_node(node)
    end

    # Records that the innermost reader (the summary being computed, else
    # the `#open_scope` body inference) read *k*. Only the direct read is
    # recorded: `#drain` follows the reverse edges transitively.
    private def note_read(k : AnyKey) : Nil
      reader = @frames.last? || @scopes.last?
      return unless reader
      read_of(k).try { |r| reader << r }
    end

    # Remembers what *k*'s summary read, and `k` joins each one's dependents.
    private def record(k : AnyKey, frame : Set(Read)) : Nil
      @reads[k] = frame
      frame.each { |r| (@dependents[r] ||= Set(AnyKey).new) << k }
    end

    # What a summary key is read as: a def by position, or a whole file.
    private def read_of(k : AnyKey) : Read?
      case k
      when Key
        {k[0], k[1]}
      when InitKey
        {k.file, WHOLE_FILE}
      when EKey
        file = k[4]
        file < 0 ? nil : {file, WHOLE_FILE}
      end
    end

    # Drops the summaries that read each read in *queue*, and theirs, until
    # no summary reading a dropped one is left. Returns every read dropped,
    # seeds included.
    private def drain(queue : Deque(Read)) : Set(Read)
      seen = Set(Read).new
      while r = queue.shift?
        next unless seen.add?(r)
        deps = @dependents.delete(r)
        next unless deps
        deps.each { |k| drop_key(k, queue) }
      end
      seen
    end

    # Forgets one summary: its cache entry, its reads, and its place in the
    # dependents of each read. Its own readers are queued whether or not it
    # was cached: a cut summary is not cached, but summaries were built on
    # it and must not survive its inputs changing.
    private def drop_key(k : AnyKey, queue : Deque(Read)) : Nil
      if inputs = @reads.delete(k)
        inputs.each do |r|
          if set = @dependents[r]?
            set.delete(k)
            @dependents.delete(r) if set.empty?
          end
        end
      end
      drop_key_metadata(k)
      if fid = file_id_of(k)
        if set = @file_keys[fid]?
          set.delete(k)
          @file_keys.delete(fid) if set.empty?
        end
      end
      @invalidated += 1 if @cache.delete(k)
      read_of(k).try { |r| queue << r }
    end

    private def drop_key_metadata(k : AnyKey) : Nil
      return unless k.is_a?(Key)
      @items.delete(k)
      shape_key = { {k[0], k[1], k[3]}, k[4] }
      if bucket = @shapes[shape_key]?
        bucket.delete(k)
        @shapes.delete(shape_key) if bucket.empty?
      end
      if fbucket = @fallback_shapes[shape_key]?
        fbucket.delete(k)
        @fallback_shapes.delete(shape_key) if fbucket.empty?
      end
    end

    private def key(def_key : {Int32, UInt64, UInt64, UInt32}, self_t : TyId, args : Array(TyId), omitted : Array(Int32)? = nil) : Key
      encoded = args.map(&.value)
      omitted.try &.each do |i|
        encoded[i] = OMITTED_ARG if i < encoded.size
      end
      {def_key[0], def_key[1], def_key[2], def_key[3], self_t.value, encoded}
    end
  end
end
