module Opal::Types
  # Where a def lives, for return-type parsing and `self`.
  record DefContext,
    ns : Semantics::TypeId,
    self_type : TyId,
    type_params : Array(String),
    param_scope : Hash(String, TyId) = EMPTY_PARAM_SCOPE do
    def scope(table : TypeTable) : Hash(String, TyId)
      return @param_scope unless @param_scope.empty?
      return EMPTY_PARAM_SCOPE if @type_params.empty?
      owner = @ns == Semantics::DefMap::PROGRAM ? nil : @ns
      h = {} of String => TyId
      @type_params.each { |p| h[p] = table.type_param(p, owner) }
      h
    end
  end

  # Immutable cached output of `Infer#run` (stored in `IDE::Typing#@results`).
  # Carries only queryable results so transient CFG/worklist/solver state,
  # CST/source references, and closures are eligible for GC as soon as
  # inference finishes.
  class InferResult
    getter types : Hash(HIR::ExprId, TyId)
    getter binding_types : Hash(HIR::BindingId, TyId)
    getter dead_binding_types : Hash(HIR::BindingId, TyId)
    getter resolutions : Hash(HIR::ExprId, CallResolution)
    getter builtin_calls : Set(HIR::ExprId)
    getter return_type : TyId
    getter ctx : DefContext
    getter completion_status : CompletionStatus

    def initialize(
      @table : TypeTable,
      @ctx : DefContext,
      @types : Hash(HIR::ExprId, TyId),
      @binding_types : Hash(HIR::BindingId, TyId),
      @dead_binding_types : Hash(HIR::BindingId, TyId),
      @resolutions : Hash(HIR::ExprId, CallResolution),
      @builtin_calls : Set(HIR::ExprId),
      @return_type : TyId,
      @completion_status : CompletionStatus = CompletionStatus::COMPLETE,
    )
    end

    def complete? : Bool
      @completion_status.complete?
    end

    def type_of(id : HIR::ExprId) : TyId
      @types[id]? || @table.unknown
    end

    # Join of every type assigned to *b* in this body.
    def binding_type(b : HIR::BindingId) : TyId
      @binding_types[b]? || @dead_binding_types[b]? || @table.unknown
    end

    def builtin_typed?(id : HIR::ExprId) : Bool
      @builtin_calls.includes?(id)
    end

    # The `initialize` overloads a `Foo.new(...)` reaches through
    # generated constructors (nil for other calls).
    def initialize_resolution(call : HIR::Expr) : CallResolution?
      return nil unless call.name == "new"
      res = @resolutions[call.id]? || return nil
      inits = res.candidates.select(&.item.name.== "initialize")
      return nil if inits.empty?
      CallResolution.new(res.kind, inits, res.family.select(&.site.item.name.== "initialize"), res.coverage, res.uncertainty)
    end

    # The type a call gets from this def's body when it is narrower than
    # its return annotation; nil otherwise.
    def narrowed_return(site : Semantics::Site, owner : Semantics::TypeId) : TyId?
      Infer.narrowed_return(@table, @ctx, @return_type, site, owner)
    end
  end

  # Flow-sensitive local type inference over one body.
  #
  # Forward dataflow on the body's `Flow::CFG`: the state is an environment
  # `HIR::BindingId → TyId` per block entry, solved with a worklist in
  # reverse postorder. Joins union the incoming types; a binding missing on
  # one incoming path was not yet assigned there and becomes nilable
  # (Crystal semantics). Branch edges refine locals (truthiness, `nil?`,
  # `is_a?`); an edge whose refinement leaves a local with no possible type
  # is infeasible. Expressions of type NoReturn (a `raise`, a call declared
  # `: NoReturn`, an `if` whose branches all return) end the reachable part
  # of their block.
  #
  # Unreachable code (after `return`, ...) is analysed afterwards in a
  # separate pass, starting from the state of the code it follows, so
  # editing it still gets completion; it never flows into reachable code.
  #
  # Block args are typed from the called method's block restriction or
  # yield summary when the closure body is entered.
  #
  # Sources of types: literals, `T.new` (and `T.new` overloads with declared
  # return types), parameter restrictions, defaults, `as`/`uninitialized`,
  # declared return types of resolved methods (with generic substitution
  # from the receiver), ivar declarations, and accessor macros.
  #
  # Unknown stays Unknown: no guessing from names.
  class Infer
    getter types : Hash(HIR::ExprId, TyId)
    getter binding_types : Hash(HIR::BindingId, TyId)
    getter ctx : DefContext
    # Types of `yield` arguments seen in this body, per position.
    getter yield_types = [] of Array(TyId)
    # Join of the `with x yield` receivers in this body.
    getter with_self : TyId? = nil

    MAX_UNION = 8
    # Times a block's entry state may change before changed bindings widen
    # to unknown.
    MAX_VISITS = 8

    alias Env = Hash(HIR::BindingId, TyId)
    alias RespondsEnv = Hash(HIR::BindingId, Set(String))
    EMPTY_RESPONDS = {} of HIR::BindingId => Set(String)

    # Loads a def's source (body lowering for yield summaries). Provided by
    # the caller; returns nil when the file cannot be read.
    alias SourceLoader = Proc(Semantics::Site, Syntax::Node?)
    alias MacroExpander = Proc(Semantics::Site, Syntax::Node, FileId?, Set(String), TyId, String?)
    # Expands inline macro templates inside a regular `method_def` body for a
    # concrete receiver scope: (def site, def CST node, defining owner ns,
    # instance scope TyId, optional generic/free-var bindings) → expanded
    # `def ... end` text, or nil on failure / budget cap.
    alias DefBodyExpander = Proc(Semantics::Site, Syntax::Node, Semantics::TypeId, TyId, Hash(String, TyId)?, String?)
    property source_loader : SourceLoader? = nil
    # Remaining depth for nested summaries (yield types of called methods).
    property summary_depth = 1
    # Shared summary cache (one per Typing). Without one, unannotated
    # returns stay unknown.
    property summaries : Summaries? = nil
    # Whether this body inference completed without budget cuts or unconverged SCCs.
    property completion_status : CompletionStatus = CompletionStatus::COMPLETE
    # Types for unrestricted params by index in the def's signature, from
    # the call being summarised.
    property param_args = [] of TyId
    # Binding-order parameter indices omitted at the call site (in `@summarising`
    # mode) whose defaults should bind their parameter.
    property omitted_params : Set(Int32)? = nil
    # Type of `yield` in this body: the caller's block value (summaries
    # for one call site), else unknown.
    property yield_value : TyId? = nil
    # Inferring a def for a summary (not a body the user is editing).
    property summarising = false
    # File the body belongs to (expansion cache keys, `__FILE__`).
    property file : FileId? = nil
    # Expands a macro call for value typing: (macro site, caller's call
    # CST node, caller file, caller local names, caller ns) → expansion
    # text, or nil on failure. Owned by `IDE::Typing` (caches, file
    # access); nil disables expansion.
    property macro_expander : MacroExpander? = nil
    property def_body_expander : DefBodyExpander? = nil

    @env = {} of HIR::BindingId => TyId
    @responds = {} of HIR::BindingId => Set(String)

    getter cfg : Flow::CFG
    # Block entry states: reachable blocks, then unreachable ones (second pass).
    @in = {} of Int32 => Env
    @in_responds = {} of Int32 => RespondsEnv
    # State at each analysed block's end, also when its end is unreachable
    # (rescue dispatch and dead code start from it).
    @end_env = {} of Int32 => Env
    @end_responds = {} of Int32 => RespondsEnv
    # Blocks whose end is reachable.
    @live_out = Set(Int32).new
    @visits = Hash(Int32, Int32).new(0)
    @pending = [] of Bool
    @rank : Array(Int32)
    @by_rank : Array(Int32)
    @main_pass = true
    # Consumer of each expression's value (`HIR` parent).
    @parent : Hash(HIR::ExprId, HIR::ExprId)
    # Calls typed by a built-in rule with no declaration to show (number
    # operators from macros, `Proc#call`).
    @builtin_calls = Set(HIR::ExprId).new

    @body : HIR::Body

    def initialize(body : HIR::Body | PreparedBody, @ctx : DefContext, @table : TypeTable)
      prepared = body.is_a?(PreparedBody) ? body : PreparedBody.new(body, @table.def_map.flags)
      @body = prepared.body
      @cfg = prepared.cfg
      @parent = prepared.parent
      @rank = prepared.rank
      @by_rank = prepared.by_rank
      @types = {} of HIR::ExprId => TyId
      @binding_types = {} of HIR::BindingId => TyId
    end

    @dead_binding_types = {} of HIR::BindingId => TyId
    # Non-unknown parameter types seeded before dataflow (kept across
    # `reset_solution` and `final_binding_types` without Unknown seeds).
    @seeded_binding_types = {} of HIR::BindingId => TyId
    # Parameter bindings eligible to take their evaluated default type.
    @default_bind_set = Set(HIR::BindingId).new

    def map : Semantics::DefMap
      @table.def_map
    end

    # Whether the call *id* took its type from a built-in rule instead of
    # a declaration (`1 + 2`, `proc.call`).
    def builtin_typed?(id : HIR::ExprId) : Bool
      @builtin_calls.includes?(id)
    end

    def run : self
      seed_params
      find_captured
      start = @env.dup
      solve(start)
      unless @captured.empty?
        # Captured locals: re-solve with the joins of the first pass as
        # their type everywhere (assignments seen later now count before).
        @captured.each { |b| (t = @binding_types[b]?) && (@captured_types[b] = t) }
        reset_solution
        solve(start.dup)
      end
      @main_pass = false
      @reached = @in.keys.to_set
      solve_dead
      final_binding_types
      self
    end

    # Clears per-solve state for a second solve of the same body (types
    # and resolutions are overwritten by it).
    private def reset_solution : Nil
      @in.clear
      @in_responds.clear
      @end_env.clear
      @end_responds.clear
      @live_out.clear
      @visits.clear
      @reentries.clear
      @jump_values.clear
      @yield_types.clear
      @with_self = nil
      @binding_types = @seeded_binding_types.dup
    end

    # Synthetic binding slot in `@env` tracking flow-sensitive narrowing of
    # `self` (`self.is_a?(T)`, `case self; when T`).
    SELF_BINDING = HIR::BindingId.new(-1)

    # Locals of this body captured by a proc literal or capturing call AND
    # potentially mutated across invocations (`meta_var.mutably_closured?` in
    # `compiler/crystal/semantic/main_visitor.cr:3558,3658`): either reassigned
    # anywhere (`RefKind::Write`) or declared inside a `while`/`until` loop.
    # Read-only captured locals stay narrowed by `if x` / `if x = expr` just
    # like Crystal 1.22+.
    @captured = Set(HIR::BindingId).new
    # Join of all assignments so far, per mutably captured local.
    @captured_types = {} of HIR::BindingId => TyId

    private def find_captured : Nil
      capturing_blocks = {} of HIR::ExprId => HIR::ScopeId
      @body.exprs.each do |e|
        next unless e.kind.block?
        owner = cfg.closure_owner[e.id]?.try { |o| @body.expr(o) } || next
        next unless owner.kind.proc_literal? || capturing_call?(owner)
        capturing_blocks[e.id] = e.scope
      end
      return if capturing_blocks.empty?
      @body.exprs.each do |x|
        next unless x.kind.local_ref?
        b = x.binding || next
        next if @captured.includes?(b)
        cur = @parent[x.id]?
        while c = cur
          if own = capturing_blocks[c]?
            unless k_in_scope?(b, own)
              if mutably_closured?(b)
                @captured << b
              end
              break
            end
          end
          cur = @parent[c]?
        end
      end
    end

    # True when *b* is reassigned anywhere (`RefKind::Write`) or declared inside
    # a `while`/`until` loop (matching Crystal's `meta_var.mutably_closured?`).
    private def mutably_closured?(b : HIR::BindingId) : Bool
      binding = @body.binding(b)
      return true if binding.references.any? { |r| r.kind.write? && !in_typeof_range?(r.range) }
      decl_expr = @body.first_assign_expr(b) || @body.type_decl_expr(b)
      if expr = decl_expr
        cur = @parent[expr.id]?
        while c = cur
          k = @body.expr(c).kind
          return true if k.while? || k.until?
          cur = @parent[c]?
        end
      end
      false
    end

    private def in_typeof_range?(range : TextRange) : Bool
      @body.scopes.any? { |s| s.kind.type_of? && s.range.covers?(range) }
    end

    private def enclosing_typeof_scope(scope : HIR::ScopeId) : HIR::ScopeId?
      sid = scope.as(HIR::ScopeId?)
      while id = sid
        s = @body.scope(id)
        return id if s.kind.type_of?
        sid = s.parent
      end
      nil
    end

    # A call whose block parameter is captured (`def f(&block)` without
    # `yield`): every candidate stores the block rather than yielding.
    private def capturing_call?(call : HIR::Expr) : Bool
      return false unless call.kind.call? && call.block
      name = call.name || return false
      # Cheap pre-check: some def with this name has a named `&block`
      # param (most block calls go to methods that yield).
      return false unless capturing_name?(name)
      cands = resolve_call(call).candidates
      !cands.empty? && cands.all? do |c|
        sig = c.match.site.item.signature || next false
        bp = sig.params.find(&.kind.block?) || next false
        !bp.name.nil? && !yields?(c.match.site)
      end
    end

    # Counts how many times a DefMap's capturing-name set was computed.
    @@capturing_names_rebuilds = Atomic(Int64).new(0_i64)

    def self.capturing_names_rebuilds : Int64
      @@capturing_names_rebuilds.get
    end

    private def capturing_name?(name : String) : Bool
      names = map.capturing_names ||= begin
        @@capturing_names_rebuilds.add(1)
        set = Set(String).new
        map.types.each do |info|
          info.members.each do |key, sites|
            sites.each do |site|
              sig = site.item.signature || next
              if sig.params.any? { |p| p.kind.block? && !p.name.nil? }
                set << key.lchop("self.")
                break
              end
            end
          end
        end
        set
      end
      names.includes?(name)
    end

    # Joins of every value assigned to each binding, taken from one final
    # replay of each analysed block, so values from earlier (not yet
    # converged) worklist iterations do not leak in.
    private def final_binding_types : Nil
      @binding_types = @seeded_binding_types.dup
      @dead_binding_types.clear
      @collecting = true
      cfg.blocks.each do |b|
        entry = @in[b.id.value]? || next
        @collecting_live = @reached.includes?(b.id.value)
        replay(b, entry) { false }
      end
    ensure
      @collecting = false
    end

    @collecting = false
    # Whether the block `final_binding_types` replays is reachable.
    @collecting_live = true

    # Tuple values of `return a, b` (the jump itself has type NoReturn).
    @jump_values = {} of HIR::ExprId => TyId

    private def source_value(x : HIR::ExprId) : TyId
      k = @body.expr(x).kind
      (k.return? || k.break? || k.next?) ? (@jump_values[x]? || nil_t) : operand(x)
    end

    # Joined type of every value the body returns (unknown when any path's
    # value is unknown); NoReturn when no path returns.
    MACRO_KINDS = {Syntax::Kind::MacroIf, Syntax::Kind::MacroUnless, Syntax::Kind::MacroFor,
                   Syntax::Kind::MacroExpression, Syntax::Kind::MacroStatement,
                   Syntax::Kind::MacroVerbatim, Syntax::Kind::MacroBegin}

    # Does the body contain macro code (`{% for %}`, `{{ }}`) that lowering
    # keeps opaque and that returns? A summary of the remaining code would
    # miss those values (`Range#bsearch` returns from a `{% for %}`).
    def opaque_macros? : Bool
      src = @source || return false
      # `{% if flag?(...) %}` / `{% unless %}` blocks: the value returned
      # inside is a platform variant of the code around it; summarising
      # without it is a best effort. Loops and expansions generate code.
      @body.exprs.any? do |x|
        x.kind.missing? && x.syntax.in?(MACRO_KINDS) && !x.syntax.macro_if? && !x.syntax.macro_unless? &&
          Syntax::Scan.contains_keyword?(src.byte_slice(x.range.start, x.range.size), "return")
      end
    end

    def return_type : TyId
      srcs = cfg.returns.select { |s| @live_out.includes?(s.block.value) }
      return @table.no_return if srcs.empty?
      ts = srcs.map { |s| s.expr.try { |x| source_value(x) } || nil_t }
      union_or_unknown(ts)
    end

    # Extracts an immutable `InferResult` holding only queryable outputs so
    # this transient solver (CFG, worklist, caches, CST/source references,
    # and closures) can be collected once `run` completes.
    def to_result : InferResult
      InferResult.new(@table, @ctx, @types, @binding_types, @dead_binding_types, @resolutions, @builtin_calls, return_type, @completion_status)
    end

    # The type a call gets from this def's body when it is narrower than
    # its return annotation (same rule as `declared_return`); nil
    # otherwise. Run on the def's own body inference, so its type params
    # (`T`) are meaningful and stay open.
    def narrowed_return(site : Semantics::Site, owner : Semantics::TypeId) : TyId?
      Infer.narrowed_return(@table, @ctx, return_type, site, owner)
    end

    def self.narrowed_return(table : TypeTable, ctx : DefContext, body_return : TyId,
                             site : Semantics::Site, owner : Semantics::TypeId) : TyId?
      item = site.item
      return nil unless item.kind.def?
      sig = item.signature || return nil
      return nil if sig.is_abstract
      text = sig.return_type || return nil
      declared = TypeExprParser.parse(text, table, ctx.ns, ctx.scope(table), file: site.file)
      return nil if declared == table.void
      return nil unless narrowed_by_body?(table, declared)
      name = item.name
      key = sig.receiver ? "self.#{name}" : name
      return nil unless owner == Semantics::DefMap::PROGRAM || !overridden_below?(table.def_map, owner, key)
      return nil if table.unknown?(body_return) || body_return == table.no_return || bare_generic?(table, body_return)
      return nil unless subtypes?(table, body_return, declared) && !subtype?(table, declared, body_return)
      body_return
    end

    # Entry state of a reachable or analysed-unreachable block.
    def block_entry(b : Flow::BlockId) : Env?
      @in[b.value]?
    end

    # Was the block reached by the main (reachable-code) analysis?
    def reachable?(b : Flow::BlockId) : Bool
      @reached.includes?(b.value)
    end

    @reached = Set(Int32).new

    def type_of(id : HIR::ExprId) : TyId
      @types[id]? || @table.unknown
    end

    # Join of every type assigned to *b* in this body.
    def binding_type(b : HIR::BindingId) : TyId
      @binding_types[b]? || @dead_binding_types[b]? || @table.unknown
    end

    # -- program points -----------------------------------------------------------

    # Environment right before *id* is evaluated (`ProgramPoint` Before),
    # by replaying its block from the block's entry state. Expressions
    # without an operation of their own (assignment targets) use the
    # operation of their parent: in `x = foo` the target sees the state
    # before the assignment.
    def env_before(id : HIR::ExprId) : Env?
      op_expr = id.as(HIR::ExprId?)
      while (x = op_expr) && !cfg.eval_block.has_key?(x)
        op_expr = @parent[x]?
      end
      target = op_expr || return nil
      blk = cfg[cfg.eval_block[target]]
      entry = @in[blk.id.value]? || return nil
      replay(blk, entry) { |op| op.kind.eval? && op.expr == target }
    end

    # Environment at a cursor *offset*: before the smallest expression
    # covering it. Between statements this is the state after the
    # preceding statement.
    def env_at(offset : UInt32) : Env?
      if e = @body.expr_at(offset)
        unless e.kind.seq? || e.kind.nop? || e.kind.missing?
          return env_before(e.id)
        end
      end
      # Whitespace: after the last operation that ends at or before offset.
      best = nil.as({Flow::Block, Int32}?)
      best_end = 0_u32
      cfg.blocks.each do |b|
        next unless @in.has_key?(b.id.value)
        b.ops.each_with_index do |op, i|
          r = @body.expr(op.expr).range
          next unless r.end <= offset && r.end >= best_end
          next if @body.expr(op.expr).kind.seq?
          best, best_end = {b, i}, r.end
        end
      end
      bb, idx = best || return nil
      entry = @in[bb.id.value]
      count = -1
      replay(bb, entry) { (count += 1) > idx }
    end

    # Type of *b* at *offset*, or nil when not known there.
    def binding_type_at(b : HIR::BindingId, offset : UInt32) : TyId?
      env_at(offset).try(&.[b]?)
    end

    # Methods proven via `responds_to?(:m)` for *b* right before *id* is
    # evaluated, or nil when none are proven there.
    def responds_to_before(id : HIR::ExprId, b : HIR::BindingId) : Set(String)?
      op_expr = id.as(HIR::ExprId?)
      while (x = op_expr) && !cfg.eval_block.has_key?(x)
        op_expr = @parent[x]?
      end
      target = op_expr || return nil
      blk = cfg[cfg.eval_block[target]]
      entry = @in[blk.id.value]? || return nil
      entry_resp = @in_responds[blk.id.value]? || EMPTY_RESPONDS
      return nil unless entry_resp.has_key?(b)
      _, resp = replay_state(blk, entry, entry_resp) { |op| op.kind.eval? && op.expr == target }
      resp[b]?
    end

    @replaying = false

    private def replay(blk : Flow::Block, entry : Env, & : Flow::Op -> Bool) : Env
      replay_state(blk, entry, EMPTY_RESPONDS) { |op| yield op }[0]
    end

    private def replay_state(blk : Flow::Block, entry : Env, entry_resp : RespondsEnv, & : Flow::Op -> Bool) : {Env, RespondsEnv}
      saved_env = @env
      saved_resp = @responds
      @replaying = true
      @env = entry.dup
      @responds = entry_resp.empty? ? {} of HIR::BindingId => Set(String) : entry_resp.dup
      blk.ops.each do |op|
        break if yield op
        @eval_scope = @body.expr(op.expr).scope
        case op.kind
        in .enter?        then enter(op.expr)
        in .bind_default? then bind_default(op.expr)
        in .eval?         then eval_expr(op.expr)
        end
      end
      {@env, @responds}
    ensure
      @env = saved_env.not_nil!
      @responds = saved_resp.not_nil!
      @replaying = false
    end

    # -- params ---------------------------------------------------------------

    private def seed_params : Nil
      @seeded_binding_types.clear
      @default_bind_set.clear
      omitted = @omitted_params
      index = -1
      @body.bindings.each do |b|
        next unless b.kind.param? || b.kind.block_param?
        index += 1
        given = @param_args[index]?
        given_known = given && !@table.unknown?(given)
        ty = if given_known
               given.not_nil!
             elsif r = b.restriction
               @table.virtualize(parse_type(r))
             else
               @table.unknown
             end
        # Splats: the call's tuple / named tuple when summarised for a
        # call; otherwise unknown sizes (`Tuple`, `NamedTuple`).
        if b.double_splat?
          ty = given_known ? given.not_nil! : (@table.named?("NamedTuple") || @table.unknown)
        elsif b.splat?
          ty = given_known ? given.not_nil! : (@table.named?("Tuple") || @table.unknown)
        elsif b.kind.block_param?
          ty = block_param_type(b.restriction, ty)
        elsif @summarising
          @default_bind_set << b.id if omitted && omitted.includes?(index)
        elsif b.restriction.nil? && !given_known
          @default_bind_set << b.id
        end
        @env[b.id] = ty
        unless @table.unknown?(ty)
          @binding_types[b.id] = ty
          @seeded_binding_types[b.id] = ty
        end
      end
    end

    # Applies an evaluated parameter default expression's type to its parameter
    # binding when eligible (standalone unrestricted defaults, or call-site
    # omitted defaults in summaries).
    private def bind_default(expr_id : HIR::ExprId) : Nil
      b = cfg.default_bindings[expr_id]? || return
      return unless @default_bind_set.includes?(b)
      dt = operand(expr_id)
      return if dt == @table.no_return || @table.unknown?(dt)
      # In standalone bodies, `def f(x = nil)` uses `nil` as an optional-param
      # sentinel rather than asserting `x` is exclusively `Nil`; binding `Nil`
      # alone would make `if x` branches infeasible.
      return if !@summarising && @table.nil_type?(dt)
      bd = @body.binding(b)
      if r = bd.restriction
        declared = @env[b]? || @table.virtualize(parse_type(r))
        ty = declared_flow(declared, dt)
        @env[b] = ty
        @responds.delete(b)
        @binding_types[b] = ty unless @replaying && !@collecting
      else
        assign(b, dt)
      end
    end

    # `&block`: a `Proc(Nil)` (the block takes no args; its value is
    # dropped); `&block : T -> _` returns the caller's block value, which
    # summaries know (`yield_value`).
    private def block_param_type(restriction : String?, declared : TyId) : TyId
      unless restriction
        return @table.proc([] of TyId, nil_t)
      end
      pt = @table[declared]
      if pt.kind.proc? && @table.unknown?(pt.args.last) && restriction.rstrip.ends_with?('_')
        if (v = @yield_value) && !@table.unknown?(v)
          return @table.proc(pt.args[0...-1], v)
        end
      end
      declared
    end

    @source : String? = nil
    # Tree the body was lowered from, when the caller has it; the call CST
    # node a macro expansion needs is found in it by range.
    @tree : Syntax::Tree? = nil

    def with_source(text : String) : self
      @source = text
      self
    end

    # Source and tree together; enables macro-call expansion.
    def with_tree(tree : Syntax::Tree) : self
      @tree = tree
      with_source(tree.text)
    end

    # -- environment ------------------------------------------------------------

    @eval_scope = HIR::ScopeId.new(0)

    private def assign(b : HIR::BindingId, ty : TyId) : Nil
      # Inside `typeof(...)`, assignments to outer bindings update only the
      # isolated `typeof` flow environment and never mutate the outer
      # binding's recorded runtime type.
      if (ts = enclosing_typeof_scope(@eval_scope)) && !k_in_scope?(b, ts)
        @env[b] = ty
        @responds.delete(b)
        return
      end
      if @captured.includes?(b) && (all = @captured_types[b]?)
        # Captured (second pass): the join of every assignment in the body.
        ty = join(all, ty)
      end
      @env[b] = ty
      @responds.delete(b)
      return if @replaying && !@collecting
      # Unreachable code (after a jump, an inactive `{% if %}` branch)
      # types a local only where it has no reachable assignment.
      live = @collecting ? @collecting_live : @main_pass
      types = live ? @binding_types : @dead_binding_types
      prev = types[b]?
      types[b] = prev ? join(prev, ty) : ty
    end

    private def join(a : TyId, b : TyId) : TyId
      return a if a == b
      u = @table.union(a, b)
      @table.member_count(u) > MAX_UNION ? @table.unknown : u
    end

    # Joins two incoming states. A binding missing on one side was not
    # assigned on that path yet: it may be Nil (except `SELF_BINDING`, whose
    # unnarrowed fallback is `@ctx.self_type`).
    private def join_env(a : Env, b : Env) : Env
      return a if a == b
      result = {} of HIR::BindingId => TyId
      a.each do |k, t|
        if k == SELF_BINDING
          o = b[k]?
          if o
            j = join(t, o)
            result[k] = j unless j == @ctx.self_type
          end
        else
          result[k] = (o = b[k]?) ? join(t, o) : join(t, nil_t)
        end
      end
      b.each do |k, t|
        next if a.has_key?(k) || k == SELF_BINDING
        result[k] = join(t, nil_t)
      end
      result
    end

    # Joins two incoming capability maps: a `responds_to?` method is proven
    # after a merge only when proven on every incoming path (intersection).
    private def join_responds(a : RespondsEnv, b : RespondsEnv) : RespondsEnv
      return EMPTY_RESPONDS if a.empty? || b.empty?
      result = {} of HIR::BindingId => Set(String)
      a.each do |k, sa|
        if sb = b[k]?
          inter = sa & sb
          result[k] = inter unless inter.empty?
        end
      end
      result
    end

    private def merge_responds(base : RespondsEnv, added : RespondsEnv) : RespondsEnv
      return base if added.empty?
      return added if base.empty?
      result = base.dup
      added.each do |k, set|
        prev = result[k]?
        result[k] = prev ? (prev | set) : set
      end
      result
    end

    private def nil_t : TyId
      @table.nil_ty
    end

    # -- dataflow -----------------------------------------------------------------

    private def solve(entry : Env) : Nil
      @pending = Array(Bool).new(cfg.blocks.size, false)
      @in[0] = entry
      @in_responds[0] = EMPTY_RESPONDS
      @pending[0] = true
      # Hard cap on block transfers: oscillating values (block results that
      # feed back into their own parameters) must not hang the server.
      budget = cfg.blocks.size * (MAX_VISITS + 2) * 4
      while (r = @pending.index(true)) && (budget -= 1) >= 0
        Cooperative.checkpoint
        @pending[r] = false
        b = cfg.blocks[@by_rank[r]]
        alive = transfer(b, @in[b.id.value], @in_responds[b.id.value]? || EMPTY_RESPONDS)
        propagate(b, alive)
      end
      if @pending.any?
        @completion_status = @completion_status.merge(CompletionStatus.incomplete(IncompleteReason::DataflowBudget))
        @summaries.try &.note_incomplete_reason(IncompleteReason::DataflowBudget)
      end
    end

    private def enqueue(b : Int32) : Nil
      @pending[@rank[b]] = true
    end

    # Runs a block's operations from *env*. Returns whether its end is
    # reachable.
    # Block holding each closure's `Enter`.
    @enter_block = {} of HIR::ExprId => Int32
    @reentries = Hash(Int32, Int32).new(0)

    private def transfer(b : Flow::Block, env : Env, resp : RespondsEnv) : Bool
      @env = env.dup
      @responds = resp.empty? ? {} of HIR::BindingId => Set(String) : resp.dup
      alive = true
      b.ops.each do |op|
        @eval_scope = @body.expr(op.expr).scope
        case op.kind
        in .enter?
          @enter_block[op.expr] = b.id.value
          enter(op.expr)
          next
        in .bind_default?
          bind_default(op.expr)
          next
        in .eval?
        end
        prev = @types[op.expr]?
        t = eval_expr(op.expr)
        if t == @table.no_return && alive
          k = @body.expr(op.expr).kind
          alive = false unless k.local_ref? || k.return? || k.break? || k.next?
        end
        notify_consumer(op.expr, b.id) if @main_pass && prev && prev != t
      end
      @end_env[b.id.value] = @env
      @end_responds[b.id.value] = @responds.empty? ? EMPTY_RESPONDS : @responds
      @live_out << b.id.value if alive && @main_pass
      alive
    end

    # A value read by an expression in another block changed (a closure's
    # value, a branch value of an `if`): reanalyse that block.
    private def notify_consumer(id : HIR::ExprId, from : Flow::BlockId) : Nil
      if blk = cfg.default_bind_block[id]?
        enqueue(blk.value) if blk != from && @in.has_key?(blk.value)
      end
      if @body.expr(id).kind.block? && (head = @enter_block[id]?)
        # Only re-enter the closure when the owning call's callee can observe
        # the block's return value to refine its own yielded block params
        # (skipping statement-only yielders and fixed block-signature methods
        # such as `each`, `map`, `times`, and `tap`).
        if closure_params_depend_on_block_value?(id)
          @reentries[head] += 1
          enqueue(head) if @in.has_key?(head) && @reentries[head] <= MAX_VISITS
        end
      end
      cur = @parent[id]?
      while c = cur
        if blk = cfg.eval_block[c]?
          enqueue(blk.value) if blk != from && @in.has_key?(blk.value)
          return
        end
        cur = @parent[c]?
      end
    end

    private def propagate(b : Flow::Block, alive : Bool) : Nil
      out_env = @end_env[b.id.value]
      out_resp = @end_responds[b.id.value]? || EMPTY_RESPONDS
      if alive
        b.succs.each_with_index do |s, i|
          refined = refine(out_env, out_resp, b, i) || next
          merge_into(s.value, refined[0], refined[1])
        end
      end
      if h = b.handler
        # An exception may occur anywhere in the block.
        in_resp = @in_responds[b.id.value]? || EMPTY_RESPONDS
        merge_into(h.value, join_env(@in[b.id.value], out_env), join_responds(in_resp, out_resp))
      end
    end

    private def merge_into(s : Int32, env : Env, resp : RespondsEnv) : Nil
      old = @in[s]?
      old_resp = @in_responds[s]? || EMPTY_RESPONDS
      new_env = old ? join_env(old, env) : env
      new_resp = old ? join_responds(old_resp, resp) : resp
      return if old && old == new_env && old_resp == new_resp
      @visits[s] += 1
      if old && @visits[s] > MAX_VISITS
        new_env = new_env.to_h { |k, t| {k, old[k]? == t ? t : @table.unknown} }
        new_resp = EMPTY_RESPONDS if new_resp != old_resp
        return if old == new_env && old_resp == new_resp
      end
      @in[s] = new_env
      @in_responds[s] = new_resp
      enqueue(s)
    end

    # State along successor *i* of *b* (0 = true edge of a branch), or nil
    # when the edge is infeasible.
    private def refine(env : Env, resp : RespondsEnv, b : Flow::Block, i : Int32) : {Env, RespondsEnv}?
      return {env, resp} unless b.terminator == Flow::Terminator::Branch
      test = b.test || return {env, resp}
      @env = env
      truthy = i == 0
      facts = edge_facts(test, truthy)
      # Captured locals are not narrowed by truthiness (`if x`, if_var.md);
      # the compiler still narrows them by `is_a?`, `nil?`, `responds_to?` and `case`.
      if test.kind.truthy? && !@captured.empty?
        truthy_locals(test.cond).each { |k| facts.delete(k) if @captured.includes?(k) }
      end
      refined_env = if facts.empty?
                      env
                    else
                      r = env.dup
                      facts.each do |k, t|
                        return nil if t == @table.no_return
                        r[k] = t
                      end
                      r
                    end
      refined_resp = merge_responds(resp, edge_responds(test, truthy))
      {refined_env, refined_resp}
    end

    private def edge_facts(test : Flow::Test, truthy : Bool) : Env
      case test.kind
      in .truthy?    then narrowing(test.cond, truthy)
      in .case_when? then case_facts(test.cond, test.subject.not_nil!, truthy)
      end
    end

    private def edge_responds(test : Flow::Test, truthy : Bool) : RespondsEnv
      case test.kind
      in .truthy?    then responds_facts(test.cond, truthy)
      in .case_when? then case_responds(test.cond, test.subject.not_nil!, truthy)
      end
    end

    # `case x` / `when T`, `when nil`, `when .nil?`, `when .is_a?(T)`,
    # `when .responds_to?(:m)`, and `in T`: refines the subject local. Value
    # conditions (`when 1`) only narrow on a match, to the value's type.
    private def case_facts(cond : HIR::ExprId, subject : HIR::ExprId, truthy : Bool) : Env
      result = {} of HIR::BindingId => TyId
      s = @body.expr(subject)
      c = @body.expr(cond)
      # `case {a, b}` / `when {T, U}`: each element against its local. A
      # match fixes every element; a miss says nothing about any one.
      if s.kind.collection? && s.syntax.tuple_node? && c.kind.collection? && c.syntax.tuple_node?
        return result unless truthy && s.children.size == c.children.size
        s.children.zip(c.children) do |se, ce|
          case_facts(ce, se, true).each { |k, v| result[k] = v }
        end
        return result
      end
      if s.kind.self?
        b = SELF_BINDING
        t = @env[SELF_BINDING]? || @ctx.self_type
      else
        b = expr_local_binding(subject) || return result
        t = @env[b]? || return result
      end
      target = case c.kind
               when .const?, .type_of?
                 ct = @table[operand(cond)]
                 ct.kind.metaclass? ? ct.args[0] : nil
               when .other?
                 if c.syntax.nilable_constant?
                   ct = @table[operand(cond)]
                   ct.kind.metaclass? ? ct.args[0] : nil
                 end
               when .literal?
                 lt = operand(cond)
                 if c.syntax.nil_node?
                   lt
                 else
                   # `when 1`: a match means x == 1 (Int32); no fact otherwise.
                   result[b] = narrow_to(t, lt) if truthy && !@table.unknown?(lt) && !c.syntax.regex_node?
                   return result
                 end
               when .call?
                 if c.receiver.nil? && c.syntax.implicit_object_call?
                   case c.name
                   when "nil?"  then nil_t
                   when "is_a?" then c.type_text.try { |tt| parse_type(tt, c) }
                   when "responds_to?"
                     if (arg = c.children[0]?) && (sym = symbol_text(arg))
                       (rn = responds_narrowing(t, sym, truthy)) && (result[b] = rn)
                     end
                     return result
                   end
                 elsif c.name == "|"
                   ct = @table[operand(cond)]
                   ct.kind.metaclass? ? ct.args[0] : nil
                 elsif c.bare_call? && c.name == "_"
                   nil
                 end
               end
      return result if target.nil? || @table.unknown?(target)
      result[b] = truthy ? narrow_to(t, target) : exclude(t, target)
      result
    end

    private def case_responds(cond : HIR::ExprId, subject : HIR::ExprId, truthy : Bool) : RespondsEnv
      return EMPTY_RESPONDS unless truthy
      s = @body.expr(subject)
      c = @body.expr(cond)
      if s.kind.collection? && s.syntax.tuple_node? && c.kind.collection? && c.syntax.tuple_node?
        return EMPTY_RESPONDS unless s.children.size == c.children.size
        result = EMPTY_RESPONDS
        s.children.zip(c.children) do |se, ce|
          result = merge_responds(result, case_responds(ce, se, true))
        end
        return result
      end
      b = expr_local_binding(subject) || return EMPTY_RESPONDS
      if c.kind.call? && c.receiver.nil? && c.syntax.implicit_object_call? && c.name == "responds_to?"
        if (arg = c.children[0]?) && (sym = symbol_text(arg)) && !sym.empty?
          return {b => Set{sym}}
        end
      end
      EMPTY_RESPONDS
    end

    # Blocks the main pass never reached (after jumps, behind infeasible
    # edges), in rank order: start from analysed predecessors, else from the
    # block they follow lexically, else from the rescued blocks, else empty.
    private def solve_dead : Nil
      @by_rank.each do |bi|
        next if @in.has_key?(bi)
        b = cfg.blocks[bi]
        env = nil.as(Env?)
        resp = nil.as(RespondsEnv?)
        b.preds.each do |p|
          e = @end_env[p.value]? || next
          r = @end_responds[p.value]? || EMPTY_RESPONDS
          if refined = refine(e, r, cfg[p], cfg[p].succs.index!(b.id))
            e, r = refined
          end
          env = env ? join_env(env, e) : e
          resp = resp ? join_responds(resp, r) : r
        end
        if env.nil? && (f = b.fallback)
          env = @end_env[f.value]?
          resp = @end_responds[f.value]? || EMPTY_RESPONDS if env
        end
        if env.nil?
          b.exc_preds.each do |p|
            e = @end_env[p.value]? || next
            r = @end_responds[p.value]? || EMPTY_RESPONDS
            env = env ? join_env(env, e) : e
            resp = resp ? join_responds(resp, r) : r
          end
        end
        env ||= {} of HIR::BindingId => TyId
        resp ||= EMPTY_RESPONDS
        @in[bi] = env
        @in_responds[bi] = resp
        transfer(b, env, resp)
      end
    end

    # Value of a join expression from its reachable sources.
    private def block_merge_type(id : HIR::ExprId) : TyId
      srcs = cfg.merges[id]? || return @table.unknown
      live = srcs.select { |s| @live_out.includes?(s.block.value) }
      live = srcs.select { |s| @end_env.has_key?(s.block.value) } if live.empty? && !@main_pass
      ts = live.compact_map { |s| source_type(s) }
      res = @table.union(ts)
      res == @table.pending && !@summarising ? @table.unknown : res
    end

    private def merge_type(id : HIR::ExprId) : TyId
      srcs = cfg.merges[id]? || return @table.unknown
      live = srcs.select { |s| @live_out.includes?(s.block.value) }
      live = srcs.select { |s| @end_env.has_key?(s.block.value) } if live.empty? && !@main_pass
      ts = live.compact_map { |s| source_type(s) }
      @table.union(ts)
    end

    private def source_type(s : Flow::Source) : TyId?
      t = s.expr.try { |x| source_value(x) } || nil_t
      case s.filter
      in .none?   then t
      in .truthy? then @table.without_nil(t)
      in .falsy?
        return t if @table.unknown?(t)
        falsy = @table.members(t).select { |m| @table.nil_type?(m) || bool?(m) }
        falsy.empty? ? nil : @table.union(falsy)
      end
    end

    # Type computed by an earlier operation.
    private def operand(id : HIR::ExprId) : TyId
      @types[id]? || @table.unknown
    end
  end
end
