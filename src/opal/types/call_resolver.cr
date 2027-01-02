require "./type_expr"

module Opal::Types
  # Candidate methods for a call on a receiver type.
  # `class_method` is true for metaclass-dispatched defs (`def self.x` and
  # `extend`ed module defs) whose `self_type` is unwrapped to the instance type.
  record MethodMatch, site : Semantics::Site, owner : Semantics::TypeId, bindings : Hash(TyId, TyId), class_method : Bool = false

  # One call argument as seen by the resolver.
  record CallArg, type : TyId, splat : Bool = false, literal : Syntax::Kind? = nil

  # Original call site: source positional/named argument order, types, literals,
  # splats, and block presence before overload matching or restriction narrowing.
  record OriginalCall,
    args : Array(CallArg),
    named : Array({String, CallArg}),
    double_splat : Bool,
    block : Bool

  alias CallSite = OriginalCall

  # Three-valued answer: eliminate a candidate only on proof.
  enum Compatibility
    Compatible
    Unknown
    Incompatible

    def worst(other : Compatibility) : Compatibility
      value >= other.value ? self : other
    end

    def best(other : Compatibility) : Compatibility
      value <= other.value ? self : other
    end
  end

  enum ResolutionKind
    Unique                 # one viable candidate
    MultipleRuntimeTargets # union-typed receiver/arguments dispatch to several
    Ambiguous              # several viable candidates, not enough type evidence
    NameOnly               # methods with this name exist but none fits the call
    Unresolved             # no method with this name
  end

  # Whether overload dispatch proved coverage across every runtime receiver and
  # argument type combination. Tracked separately from `ResolutionKind` so a
  # single surviving candidate with uncovered union cases keeps navigation
  # targets without claiming complete coverage.
  enum Coverage
    Complete # every runtime receiver & dispatch-relevant argument combo covered
    Partial  # at least one concrete runtime receiver/arg combo has no matching overload
    Unknown  # cannot be proven (unknown receiver/arg, hidden arity, truncation, ambiguity, incomplete decls)
  end

  # Explicit reason `DispatchResult#coverage` is `Unknown` (or `None` when
  # coverage is known to be `Complete` or `Partial`).
  enum UncertaintyReason
    None
    UnknownReceiver
    UnknownArgument
    HiddenArity
    ComboTruncation
    CandidateCap
    AmbiguousOverloads
    IncompleteDeclarations
  end

  # A matched candidate bound to a call: parameter mapping, per-argument
  # restricted types routed to this overload, autocast decisions, and omitted
  # defaulted parameters.
  class MatchedCall
    getter match : MethodMatch
    # `self` for the candidate's signature (receiver instance type).
    getter self_type : TyId
    # Parameter index per positional argument (nil after a splat argument).
    getter arg_params : Array(Int32?)
    # Parameter index per named argument (a double splat collects extras).
    getter named_params : Array(Int32?)
    # Unknown when the call's splat/double-splat arguments hide the arity.
    getter structural : Compatibility
    # Best type compatibility over the call's runtime type combinations.
    property compat = Compatibility::Incompatible
    # Parsed restrictions by parameter index (nil: unrestricted).
    getter restrictions = {} of Int32 => TyId?
    # Later occurrences of a free variable use the first binding. Index
    # by argument because several arguments can map to one splat parameter.
    property bound_restrictions : Hash(Int32, TyId)?
    # Original call argument types (positional, then named).
    property arg_types = [] of TyId
    # Per-argument restricted/cast types routed to this candidate (same order
    # as `arg_types`). Unrestricted and bare `forall T` parameters retain the
    # full original union type, matching Crystal's `restrict` semantics.
    property matched_arg_types = [] of TyId
    # Argument indices (in `arg_types` order) matched via autocasting.
    getter cast_args = Set(Int32).new
    # Signature parameter indices with defaults omitted at this call site
    # (empty when `structural` is not `Compatible`).
    property omitted_params = [] of Int32
    # Names of the call's named arguments (same order as `named_params`).
    property named_names = [] of String

    def initialize(@match, @self_type, @arg_params, @named_params, @structural)
    end

    def item : Items::Item
      match.site.item
    end

    def signature : Items::Signature?
      item.signature
    end

    # Effective argument type routed to this candidate at call-arg index *i*:
    # the restricted/cast type when computed, else the original call arg type.
    def effective_arg_type(i : Int32) : TyId?
      @matched_arg_types[i]? || @arg_types[i]?
    end
  end

  alias CallCandidate = MatchedCall

  struct DispatchResult
    getter kind : ResolutionKind
    # Viable candidates (empty for NameOnly / Unresolved).
    getter candidates : Array(MatchedCall)
    # Every method with the call's name on the receiver, for display when
    # nothing fits (unfinished calls).
    getter family : Array(MethodMatch)
    # Whether every runtime receiver/argument combination is covered.
    getter coverage : Coverage
    # Why coverage is `Unknown` (or `None`).
    getter uncertainty : UncertaintyReason

    def initialize(
      @kind : ResolutionKind,
      @candidates : Array(MatchedCall),
      @family : Array(MethodMatch),
      @coverage : Coverage = Coverage::Unknown,
      @uncertainty : UncertaintyReason = UncertaintyReason::None,
    )
    end

    def self.unresolved(
      coverage : Coverage = Coverage::Unknown,
      uncertainty : UncertaintyReason = UncertaintyReason::None,
    ) : DispatchResult
      new(ResolutionKind::Unresolved, [] of MatchedCall, [] of MethodMatch, coverage, uncertainty)
    end

    def matches : Array(MethodMatch)
      candidates.map(&.match)
    end

    def complete? : Bool
      @coverage.complete?
    end

    def partial? : Bool
      @coverage.partial?
    end
  end

  alias CallResolution = DispatchResult

  # Overload resolution: structural argument binding, three-valued type
  # compatibility, bounded relevant-dimension specificity ranking, per-overload
  # restriction narrowing, and coverage tracking.
  #
  # Union-typed arguments are expanded ONLY at dispatch-relevant positions
  # (positions where at least one bound candidate has a non-TypeParam type
  # restriction, mirroring Crystal's `Cover#compute_fast_cover`), up to
  # `MAX_COMBOS` combinations. Unknown argument types keep every structurally
  # viable candidate that a definitely matching, at least as specific candidate
  # does not shadow.
  class CallResolver
    MAX_COMBOS       = 16
    MAX_CANDIDATES   = 32
    EMPTY_INT_PARAMS = [] of Int32?

    # Autocasting allowed in `matches` (off for exact-match passes, nested
    # component checks, and specificity).
    @cast = true

    # Reports whether a source def's body yields, so a def with no `&block`
    # still accepts a block.
    property yields : Proc(Semantics::Site, Bool)? = nil
    # Count of union-argument Cartesian expansions truncated at `MAX_COMBOS`.
    getter combo_truncations = 0
    property on_combo_truncation : Proc(Nil)? = nil

    def initialize(@table : TypeTable)
    end

    def map : Semantics::DefMap
      @table.def_map
    end

    # *groups*: candidates per receiver member type (`self` of each group).
    # Empty `matches` entries represent receiver union members lacking a method
    # with this name (contributing to `Coverage::Partial` unless declarations
    # are incomplete).
    def resolve(
      groups : Array({TyId, Array(MethodMatch)}),
      site : OriginalCall,
      *,
      receiver_unknown : Bool = false,
      uncovered_receivers : Int32 = 0,
      declarations_incomplete : Bool = false,
    ) : DispatchResult
      family = [] of MethodMatch
      groups.each { |(_, ms)| family.concat(ms) }
      decl_incomplete = declarations_incomplete || groups_declarations_incomplete?(groups)
      if family.empty?
        if receiver_unknown
          return DispatchResult.unresolved(Coverage::Unknown, UncertaintyReason::UnknownReceiver)
        elsif decl_incomplete
          return DispatchResult.unresolved(Coverage::Unknown, UncertaintyReason::IncompleteDeclarations)
        else
          return DispatchResult.unresolved(Coverage::Partial, UncertaintyReason::None)
        end
      end

      arg_types = site_arg_types(site)
      named_names = site_named_names(site)
      winners = [] of MatchedCall
      all_unique = true
      any_uncovered = uncovered_receivers > 0
      any_candidate_cap = false
      uncertainty = UncertaintyReason::None

      groups.each do |(self_t, matches)|
        if matches.empty?
          any_uncovered = true
          next
        end
        any_candidate_cap = true if matches.size > MAX_CANDIDATES
        bound = [] of MatchedCall
        limit = Math.min(matches.size, MAX_CANDIDATES)
        limit.times do |i|
          if c = bind(matches[i], self_t, site, arg_types, named_names)
            bound << c
          end
        end
        if bound.empty?
          any_uncovered = true
          next
        end
        group_winners, unique, uncovered, group_uncertainty = rank(bound, site, arg_types)
        all_unique &&= unique
        any_uncovered ||= uncovered
        uncertainty = merge_uncertainty(uncertainty, group_uncertainty)
        winners.concat(group_winners)
      end

      kind = if winners.empty?
               ResolutionKind::NameOnly
             elsif winners.size == 1
               ResolutionKind::Unique
             elsif all_unique
               ResolutionKind::MultipleRuntimeTargets
             else
               ResolutionKind::Ambiguous
             end

      if receiver_unknown
        uncertainty = UncertaintyReason::UnknownReceiver
      elsif decl_incomplete
        uncertainty = UncertaintyReason::IncompleteDeclarations if uncertainty.none?
      elsif any_candidate_cap
        uncertainty = UncertaintyReason::CandidateCap if uncertainty.none?
      elsif !all_unique && !any_uncovered && !winners.empty? && uncertainty.none?
        uncertainty = UncertaintyReason::AmbiguousOverloads
      end

      coverage = if receiver_unknown || decl_incomplete
                   Coverage::Unknown
                 elsif any_uncovered || winners.empty?
                   Coverage::Partial
                 elsif all_unique && uncertainty.none? && !any_candidate_cap
                   Coverage::Complete
                 else
                   Coverage::Unknown
                 end

      DispatchResult.new(kind, winners, family, coverage, uncertainty)
    end

    private def groups_declarations_incomplete?(groups : Array({TyId, Array(MethodMatch)})) : Bool
      return true if map.stats.any_capped?
      return false if map.incomplete_types.empty?
      groups.any? do |(self_t, matches)|
        st = @table[self_t]
        case st.kind
        when .named?
          id = st.def_id
          id ? map.declarations_incomplete?(id, class_side: matches.any?(&.class_method)) : false
        when .metaclass?
          inner = @table[st.args[0]]
          id = inner.kind.named? ? inner.def_id : nil
          id ? map.declarations_incomplete?(id, class_side: true) : false
        when .unknown?
          map.declarations_incomplete?(Semantics::DefMap::PROGRAM)
        else
          false
        end
      end
    end

    private def merge_uncertainty(a : UncertaintyReason, b : UncertaintyReason) : UncertaintyReason
      a.none? ? b : a
    end

    # -- structural binding ---------------------------------------------------------

    private def site_arg_types(site : OriginalCall) : Array(TyId)
      total = site.args.size + site.named.size
      return EMPTY_ARGS if total == 0
      arr = Array(TyId).new(total)
      site.args.each { |a| arr << a.type }
      site.named.each { |(_, a)| arr << a.type }
      arr
    end

    private def site_named_names(site : OriginalCall) : Array(String)
      return EMPTY_NAMES if site.named.empty?
      site.named.map(&.[0])
    end

    # Binds arguments to parameters, or nil when the call cannot fit.
    def bind(m : MethodMatch, self_t : TyId, site : OriginalCall,
             arg_types : Array(TyId)? = nil, named_names : Array(String)? = nil) : MatchedCall?
      c = bind_params(m, self_t, site) || return nil
      at = arg_types || site_arg_types(site)
      c.arg_types = at
      c.matched_arg_types = at
      c.named_names = named_names || site_named_names(site)
      bind_restrictions(c) unless at.empty? || c.structural.unknown?
      c
    end

    private def bind_params(m : MethodMatch, self_t : TyId, site : OriginalCall) : MatchedCall?
      sig = m.site.item.signature
      unless sig
        arg_params = site.args.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.args.size, nil)
        named_params = site.named.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.named.size, nil)
        return MatchedCall.new(m, self_t, arg_params, named_params, Compatibility::Unknown)
      end
      params = sig.params
      structural = Compatibility::Compatible
      # A block parameter makes the block mandatory on a def; without one a
      # block is an error. A
      # source def whose body yields, is the same (`delegate`'s forwarding
      # overload has the plain one's header and no `&block`): it needs a
      # block and cannot be called without one. Macro blocks are optional
      # and always accepted (a macro may use `&block`, `{{ yield }}`, or
      # ignore a passed block).
      unless m.site.item.kind.macro?
        requires_block = sig.requires_block?
        if site.block
          return nil unless requires_block || source_yields?(m.site)
        else
          return nil if requires_block
        end
      end

      splat_idx = params.index(&.kind.splat?)
      pos_limit = splat_idx || params.size
      splat_named = splat_idx && params[splat_idx].name ? splat_idx : nil
      dsplat = params.index(&.kind.double_splat?)

      bound_mask = 0_u64
      bound_set = params.size > 64 ? Set(Int32).new : nil
      arg_params = site.args.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.args.size)
      next_pos = 0
      hidden_positional = false
      site.args.each do |a|
        if a.splat || hidden_positional
          # `*xs`: unknown count from here on.
          hidden_positional = true
          structural = Compatibility::Unknown
          arg_params << nil
          next
        end
        while next_pos < pos_limit && !params[next_pos].kind.positional?
          next_pos += 1
        end
        if next_pos < pos_limit
          arg_params << next_pos
          if bs = bound_set
            bs << next_pos
          else
            bound_mask |= 1_u64 << next_pos
          end
          next_pos += 1
        elsif splat_named
          arg_params << splat_named
        else
          return nil
        end
      end

      named_params = site.named.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.named.size)
      site.named.each do |(name, _)|
        idx = params.index { |p| p.kind.positional? && p.call_name == name }
        if idx
          already = if bs = bound_set
                      bs.includes?(idx)
                    else
                      (bound_mask & (1_u64 << idx)) != 0
                    end
          return nil if already && !hidden_positional
          if bs = bound_set
            bs << idx
          else
            bound_mask |= 1_u64 << idx
          end
          named_params << idx
        elsif dsplat
          named_params << dsplat
        else
          return nil
        end
      end

      omitted = [] of Int32
      params.each_with_index do |p, i|
        next unless p.kind.positional?
        is_bound = if bs = bound_set
                     bs.includes?(i)
                   else
                     (bound_mask & (1_u64 << i)) != 0
                   end
        next if is_bound
        if p.default.nil?
          # Could still come from `*xs` (positional) or `**opts` (by name).
          named_only = splat_idx && i > splat_idx
          if site.double_splat || (hidden_positional && !named_only)
            structural = Compatibility::Unknown
          else
            return nil
          end
        else
          omitted << i
        end
      end
      cand = MatchedCall.new(m, self_t, arg_params, named_params, structural)
      cand.omitted_params = omitted if structural.compatible? && !omitted.empty?
      cand
    end

    private def argument_restriction(c : MatchedCall, pi : Int32, index : Int32) : TyId?
      if bound = c.bound_restrictions.try(&.[index]?)
        return bound
      end
      restriction(c, pi)
    end

    # Bind from the original call (semantic/method_lookup.cr)
    # before enumerating runtime combinations. Keep the declared restrictions
    # intact for specificity comparisons between overloads.
    private def bind_restrictions(c : MatchedCall) : Nil
      sig = c.signature || return
      return if sig.free_vars.empty? && !free_owner_params(c, sig) && !sig.params.any?(&.kind.double_splat?)
      bindings = {} of TyId => TyId
      params = c.arg_params + c.named_params
      # Ordinary named arguments expand back into positional order.
      # After a splat, named-only arguments retain their supplied order.
      indices = 0...params.size
      order = if c.named_params.size > 1 && !sig.params.any? { |p| p.kind.splat? || p.kind.double_splat? }
                indices.to_a.sort_by! { |i| params[i] || sig.params.size }
              else
                indices
              end
      order.each do |index|
        pi = params[index] || next
        param = sig.params[pi]
        pattern = restriction(c, pi) || next
        if param.kind.double_splat? && param.restriction.try(&.lstrip.starts_with?("**"))
          next unless params.index(pi) == index
          positions = indices.select { |i| params[i] == pi }
          names = positions.map { |i| c.named_names[i - c.arg_params.size] }
          tuple = @table.named_tuple(names, positions.map { |i| c.arg_types[i] })
          bound = @table[bind_pattern(pattern, tuple, bindings, c)]
          overrides = c.bound_restrictions ||= {} of Int32 => TyId
          positions.each_with_index do |pos, j|
            key = bound.names.index(names[j])
            overrides[pos] = key ? bound.args[key] : @table.unknown
          end
          next
        end
        next unless Subst.open?(@table, pattern)
        actual = c.arg_types[index]
        packed = param.kind.splat? && param.restriction.try(&.lstrip.starts_with?('*'))
        if packed
          next if index > 0 && params[index - 1] == pi
          actual = @table.tuple(c.arg_types[index, params.count(pi)])
        end
        bound = bind_pattern(pattern, actual, bindings, c)
        next if bound == pattern
        overrides = c.bound_restrictions ||= {} of Int32 => TyId
        overrides[index] = bound
        if packed
          (1...params.count(pi)).each { |j| overrides[index + j] = bound }
        end
      end
    end

    # Unlike inference unification, a repeated variable restricts the next
    # value. Walk nested patterns left to right, including repeats inside
    # one tuple. Unresolved projections cannot establish a contradiction.
    private def bind_pattern(pattern : TyId, actual : TyId, bindings : Hash(TyId, TyId), c : MatchedCall) : TyId
      p = @table[pattern]
      if p.kind.type_param?
        return pattern unless p.def_scope == c.item.object_id || p.def_id == c.match.owner
        if earlier = bindings[pattern]?
          return earlier
        end
        a = @table[actual]
        bindings[pattern] = a.virtual || a.kind.pending? || a.kind.no_return? || Subst.open?(@table, actual) ? @table.unknown : actual
        return pattern
      end
      return pattern if p.args.empty?
      a = @table[actual]
      parts = a.args
      if p.kind.named? && a.kind.named? && a.def_id != p.def_id
        owner = p.def_id.not_nil!
        inherited = @table.generic_bindings_for(a.def_id.not_nil!, a.args, owner)
        parts = map[owner].type_params.map { |name| inherited[@table.type_param(name, owner)]? || @table.unknown }
      elsif p.kind.union?
        # For a union value, Crystal removes the concrete alternatives
        # before binding a bare variable (semantic/restrictions.cr).
        # A single value, including Nil, restricts each arm directly.
        parts = p.args.map do |arm|
          if !@table[arm].kind.type_param?
            @table.unknown
          elsif !a.kind.union?
            actual
          else
            remaining = a.args.reject do |member|
              p.args.any? do |other|
                other != arm && !Subst.open?(@table, other) && matches_exactly(member, other).compatible?
              end
            end
            @table.union(remaining)
          end
        end
      elsif p.kind != a.kind
        parts = EMPTY_ARGS
      end
      args = p.args.map_with_index do |part, i|
        j = p.kind.named_tuple? ? a.names.index(p.names[i]) : i
        value = j ? parts[j]? : nil
        bind_pattern(part, value || @table.unknown, bindings, c)
      end
      Subst.rebuild(@table, pattern, args)
    end

    # -- ranking --------------------------------------------------------------------

    # Winners over all dispatch-relevant argument type combinations, whether
    # every combination had exactly one definite winner, whether any concrete
    # combination was uncovered (`kept.empty?`), and the primary uncertainty
    # reason when coverage is unknown.
    private def rank(
      cands : Array(MatchedCall),
      site : OriginalCall,
      arg_types : Array(TyId),
    ) : {Array(MatchedCall), Bool, Bool, UncertaintyReason}
      return {cands, false, true, UncertaintyReason::None} if cands.empty?
      winners = [] of MatchedCall
      cast_winners = Set(MatchedCall).new
      unique = true
      uncovered = false
      uncertainty = UncertaintyReason::None

      if cands.any?(&.structural.unknown?)
        uncertainty = UncertaintyReason::HiddenArity
      end

      relevant = relevant_arg_positions(cands, site, arg_types.size)
      truncated = each_relevant_combo(arg_types, relevant) do |types|
        # A candidate the arguments fit without autocasting wins over those
        # that need a cast (`f(x : Int64)` vs `f(x)` with `1` picks `f(x)`);
        # several cast-only fits stay ambiguous, like the compiler's error.
        used_cast = false
        comps = viable(cands, site, types, cast: false)
        unless comps.any?(&.[1].compatible?)
          cast_comps = viable(cands, site, types, cast: true)
          if !cast_comps.empty? && (comps.empty? || cast_comps.any?(&.[1].compatible?))
            comps = cast_comps
            used_cast = true
          end
        end
        kept = comps.reject do |(c, _)|
          comps.any? do |(d, dk)|
            d != c && ((dk.compatible? && shadows?(d, c, cands, site)) || overrides?(d, c, cands, site))
          end
        end
        if kept.empty?
          uncovered = true
          unique = false
        else
          kept.each do |(c, k)|
            c.compat = c.compat.best(k)
            cast_winners << c if used_cast
            winners << c unless winners.includes?(c)
          end
          unless kept.size == 1 && kept[0][1].compatible?
            unique = false
            if uncertainty.none?
              if types.any? { |t| @table.unknown?(t) }
                uncertainty = UncertaintyReason::UnknownArgument
              else
                uncertainty = UncertaintyReason::AmbiguousOverloads
              end
            end
          end
        end
      end

      if truncated
        unique = false
        uncertainty = UncertaintyReason::ComboTruncation
      end

      # Declaration order, not combination order.
      winners.sort_by! { |c| cands.index!(c) } if winners.size > 1
      # Populate per-candidate narrowed/cast argument types (Crystal `restrict`).
      winners.each do |c|
        populate_matched_args(c, site, arg_types, allow_cast: cast_winners.includes?(c))
      end
      {winners, unique, uncovered, uncertainty}
    end

    # Dispatch-relevant argument positions: indices where at least one bound
    # candidate has a non-TypeParam restriction (mirroring Crystal's
    # `Cover#compute_fast_cover`). A first bare `T` binds the full union.
    # A later `T` is constrained and can require splitting.
    private def relevant_arg_positions(cands : Array(MatchedCall), site : OriginalCall, total : Int32) : Array(Bool)
      rel = Array(Bool).new(total, false)
      return rel if total == 0
      cands.each do |c|
        next unless c.signature
        c.arg_params.each_with_index do |pi, i|
          next unless pi && !rel[i]
          if rt = argument_restriction(c, pi, i)
            rel[i] = true unless @table[rt].kind.type_param?
          end
        end
        c.named_params.each_with_index do |pi, j|
          idx = site.args.size + j
          next unless pi && !rel[idx]
          if rt = argument_restriction(c, pi, idx)
            rel[idx] = true unless @table[rt].kind.type_param?
          end
        end
      end
      rel
    end

    # Computes per-argument restricted/cast types routed to *c* according to
    # Crystal's `restrict(original_arg, param_restriction)` rules:
    # - Unrestricted params and bare `forall T` keep the full original union.
    # - Restricted params filter union members to those satisfying the
    #   restriction (`pick(SubA | String)` -> `SubA`, `unbox(Box(String) | Int32)` -> `Box(String)`).
    # - Autocast matches bind to the matched cast target (`u_cast(1)` -> `Int64`)
    #   and record the index in `c.cast_args`.
    private def populate_matched_args(c : MatchedCall, site : OriginalCall, arg_types : Array(TyId), *, allow_cast : Bool) : Nil
      return if arg_types.empty?
      sig = c.signature || return
      matched : Array(TyId)? = nil
      splat_tuples = nil.as(Hash(Int32, Array(Int32))?)

      c.arg_params.each_with_index do |pi, i|
        next unless pi
        p = sig.params[pi]
        if p.kind.splat? && p.restriction.try(&.lstrip.starts_with?('*'))
          rt = argument_restriction(c, pi, i) || next
          rty = @table[rt]
          if rty.kind.tuple?
            splat_tuples ||= begin
              h = {} of Int32 => Array(Int32)
              c.arg_params.each_with_index { |pidx, idx| (h[pidx] ||= [] of Int32) << idx if pidx }
              h
            end
            pos = splat_tuples[pi].index(i)
            if pos && (elem_rt = rty.args[pos]?)
              restricted, was_cast = restrict_arg(arg_types[i], elem_rt, site.args[i].literal, allow_cast: allow_cast)
              if restricted != arg_types[i]
                matched ||= arg_types.dup
                matched[i] = restricted
              end
              c.cast_args << i if was_cast
            end
          end
          next
        end
        rt = argument_restriction(c, pi, i) || next
        restricted, was_cast = restrict_arg(arg_types[i], rt, site.args[i].literal, allow_cast: allow_cast)
        if restricted != arg_types[i]
          matched ||= arg_types.dup
          matched[i] = restricted
        end
        c.cast_args << i if was_cast
      end

      c.named_params.each_with_index do |pi, j|
        next unless pi
        idx = site.args.size + j
        rt = argument_restriction(c, pi, idx) || next
        restricted, was_cast = restrict_arg(arg_types[idx], rt, site.named[j][1].literal, allow_cast: allow_cast)
        if restricted != arg_types[idx]
          matched ||= arg_types.dup
          matched[idx] = restricted
        end
        c.cast_args << idx if was_cast
      end

      c.matched_arg_types = matched || arg_types
    end

    # Restricts *actual* against *rt* (Crystal's `Type#restrict`), returning
    # `{restricted_type, used_autocast}`.
    private def restrict_arg(actual : TyId, rt : TyId, literal : Syntax::Kind?, *, allow_cast : Bool) : {TyId, Bool}
      return {actual, false} if @table.unknown?(actual) || @table.unknown?(rt)
      rty = @table[rt]
      return {actual, false} if rty.kind.type_param?

      kept = [] of TyId
      @table.each_member(actual) do |m|
        k = without_cast { matches(m, rt, nil) }
        next if k.incompatible?
        # Coerce Proc return type to Nil when matched against `-> ` / `Proc(..., Nil)`
        # (matching Crystal's `ProcInstanceType#restrict`).
        mt = @table[m]
        if mt.kind.proc? && rty.kind.proc? && mt.args.size == rty.args.size &&
           (rty.args.last == @table.void || @table.nil_type?(rty.args.last)) &&
           !@table.nil_type?(mt.args.last)
          kept << @table.proc(mt.args[0...-1], @table.named!("Nil"))
        else
          kept << m
        end
      end
      return {@table.union(kept), false} unless kept.empty?

      if allow_cast && !@table[actual].kind.union?
        a = @table[actual]
        cast_targets = [] of TyId
        @table.each_member(rt) do |rm|
          r = @table[rm]
          next unless r.kind.named? && a.kind.named?
          if autocast?(a, r, literal) || (literal.try(&.symbol_node?) && map[r.def_id.not_nil!].kind.enum?)
            cast_targets << rm
          end
        end
        return {@table.union(cast_targets), true} unless cast_targets.empty?
      end
      {actual, false}
    end

    private def viable(cands : Array(MatchedCall), site : OriginalCall, types : Array(TyId), cast : Bool) : Array({MatchedCall, Compatibility})
      without_cast(!cast) do
        cands.compact_map do |c|
          k = compat(c, site, types)
          k.incompatible? ? nil : {c, k}
        end
      end
    end

    private def without_cast(off : Bool = true, &)
      saved = @cast
      @cast = false if off
      begin
        yield
      ensure
        @cast = saved
      end
    end

    # A source def can accept a block without declaring `&block`: ask the
    # oracle whether the def's body yields.
    private def source_yields?(site : Semantics::Site) : Bool
      site.item.origin.source? && @yields.try(&.call(site)) || false
    end

    # Does definite candidate *d* hide *c*: at least as specific, and
    # strictly more specific or earlier (nearer ancestor: an override)?
    private def shadows?(d : MatchedCall, c : MatchedCall, order : Array(MatchedCall), site : OriginalCall) : Bool
      return false unless at_least_as_specific?(d, c, site)
      !at_least_as_specific?(c, d, site) || order.index!(d) < order.index!(c)
    end

    # *d* redefines *c* in a nearer ancestor with the same restrictions
    # (an override or an abstract def's implementation): whatever the
    # argument types, *c* is never called.
    private def overrides?(d : MatchedCall, c : MatchedCall, order : Array(MatchedCall), site : OriginalCall) : Bool
      return false unless d.match.owner != c.match.owner && order.index!(d) < order.index!(c)
      at_least_as_specific?(d, c, site) && at_least_as_specific?(c, d, site)
    end

    # Every argument's restriction in *a* is within *b*'s (no restriction is
    # the widest).
    private def at_least_as_specific?(a : MatchedCall, b : MatchedCall, site : OriginalCall) : Bool
      params_at_least_as_specific?(a, a.arg_params, b, b.arg_params) &&
        params_at_least_as_specific?(a, a.named_params, b, b.named_params)
    end

    private def params_at_least_as_specific?(
      a : MatchedCall, pa_list : Array(Int32?),
      b : MatchedCall, pb_list : Array(Int32?),
    ) : Bool
      n = Math.min(pa_list.size, pb_list.size)
      n.times do |i|
        rb = pb_list[i].try { |pi| restriction(b, pi) }
        next if rb.nil?
        ra = pa_list[i].try { |pi| restriction(a, pi) }
        return false if ra.nil?
        ok = without_cast do
          all_ok = true
          @table.each_member(ra) do |m|
            unless matches(m, rb, nil).compatible?
              all_ok = false
              break
            end
          end
          all_ok
        end
        return false unless ok
      end
      true
    end

    # Yields argument type combinations expanded ONLY over *relevant* union
    # positions (bounded by `MAX_COMBOS`). Returns `true` if truncated.
    private def each_relevant_combo(all : Array(TyId), relevant : Array(Bool), & : Array(TyId) ->) : Bool
      count = 1
      all.each_with_index do |t, i|
        next unless relevant[i]
        n = @table.member_count(t)
        if n > 1
          count *= n
          if count > MAX_COMBOS
            @combo_truncations += 1
            @on_combo_truncation.try(&.call)
            yield all
            return true
          end
        end
      end
      if count == 1
        yield all
        return false
      end
      result = [[] of TyId]
      all.each_with_index do |t, i|
        if relevant[i] && @table.member_count(t) > 1
          opts = @table.members(t)
          result = result.flat_map { |prefix| opts.map { |o| prefix + [o] } }
        else
          result.each { |prefix| prefix << t }
        end
      end
      result.each { |combo| yield combo }
      false
    end

    # Compatibility of *c* with one type combination.
    def compat(c : MatchedCall, site : OriginalCall, types : Array(TyId)) : Compatibility
      result = c.structural
      splat_checked = false
      c.arg_params.each_with_index do |pi, i|
        next unless pi
        # Splat type restriction (`*args : *T` or `*args : *Tuple(A, B)`):
        # restricts the tuple of collected args, not each individual element.
        if c.signature.try { |s| p = s.params[pi]; p.kind.splat? && p.restriction.try(&.lstrip.starts_with?('*')) }
          next if splat_checked
          splat_checked = true
          r = argument_restriction(c, pi, i) || next
          rt = @table[r]
          if rt.kind.tuple?
            splat_indices = [] of Int32
            c.arg_params.each_with_index { |pidx, idx| splat_indices << idx if pidx == pi }
            return Compatibility::Incompatible unless splat_indices.size == rt.args.size
            splat_indices.each_with_index do |idx, k|
              result = result.worst(matches(types[idx], rt.args[k], site.args[idx].literal))
              return result if result.incompatible?
            end
          elsif !rt.kind.type_param?
            result = result.worst(Compatibility::Unknown)
          end
          next
        end
        r = argument_restriction(c, pi, i) || next
        result = result.worst(matches(types[i], r, site.args[i].literal))
        return result if result.incompatible?
      end
      c.named_params.each_with_index do |pi, i|
        next unless pi
        r = argument_restriction(c, pi, site.args.size + i) || next
        result = result.worst(matches(types[site.args.size + i], r, site.named[i][1].literal))
        return result if result.incompatible?
      end
      result
    end

    # Scoped type parameters visible in a method's signature: the owner's own
    # type params, the method's `forall` free vars (scoped to *def_scope* so
    # they never collide with caller or owner params), plus any inherited
    # generic type params present in *bindings* (e.g. `include Queryable(User)`
    # making `T` visible in both macro-emitted and hand-written defs of the
    # includer), without shadowing a type directly declared on *owner_id*.
    def self.signature_tparams(
      map : Semantics::DefMap,
      table : TypeTable,
      owner_id : Semantics::TypeId,
      sig : Items::Signature,
      bindings : Hash(TyId, TyId),
      def_scope : UInt64 = 0_u64,
    ) : Hash(String, TyId)
      owner = map[owner_id]
      tparams = table.param_scope(owner_id, sig.free_vars, def_scope)
      bindings.each do |k, v|
        next if table.unknown?(v)
        name = table[k].param || next
        next if tparams.has_key?(name)
        next if owner.types.has_key?(name)
        tparams[name] = k
      end
      tparams
    end

    # Parsed restriction of parameter *pi* with the receiver's generic
    # bindings applied; nil when unrestricted. A class method called on a
    # bare generic (`Set.new([1])`) leaves the receiver's own params free:
    # the arguments bind them, so `Indexable(T)` fits any Indexable.
    def restriction(c : MatchedCall, pi : Int32) : TyId?
      c.restrictions.fetch(pi) do
        c.restrictions[pi] = begin
          sig = c.signature.not_nil!
          text = sig.params[pi].restriction
          if text
            tparams = CallResolver.signature_tparams(map, @table, c.match.owner, sig, c.match.bindings, c.match.site.item.object_id)
            t = TypeExprParser.parse(text, @table, c.match.owner, tparams, c.self_type, file: c.match.site.file, structural_patterns: true)
            bindings = free_owner_params(c, sig) || c.match.bindings
            Subst.apply(@table, t, bindings)
          end
        end
      end
    end

    # Bindings without the receiver's own type params, for a class method
    # (or constructor) of the receiver's type called on it bare; nil for
    # other calls.
    private def free_owner_params(c : MatchedCall, sig : Items::Signature) : Hash(TyId, TyId)?
      return nil unless sig.receiver || c.match.class_method || c.item.name == "initialize"
      st = @table[c.self_type]
      return nil unless st.kind.named? && st.args.empty? && st.def_id == c.match.owner
      owner = c.match.owner
      return nil if map[owner].type_params.empty?
      c.match.bindings.reject { |k, _| @table[k].def_id == owner }
    end

    # `matches` without autocasting: the value already has the
    # restriction's type (summaries bind such params to the argument type).
    def matches_exactly(actual : TyId, restriction : TyId) : Compatibility
      without_cast { matches(actual, restriction, nil) }
    end

    # Does a value of type *actual* satisfy *restriction*?
    def matches(actual : TyId, restriction : TyId, literal : Syntax::Kind?) : Compatibility
      return Compatibility::Unknown if @table.unknown?(actual) || @table.unknown?(restriction)
      a = @table[actual]
      r = @table[restriction]
      return Compatibility::Compatible if a.kind.no_return? || r.kind.type_param?
      return Compatibility::Incompatible if r.kind.no_return? && !a.kind.type_param?
      # Check union *actual* BEFORE union *restriction* so union-vs-union
      # (`Int32 | Float64` against `Int | Float`) tests each actual member
      # against the entire restriction union (Crystal never autocasts union
      # expressions member-by-member).
      if a.kind.union?
        all_compat = true
        all_incompat = true
        without_cast do
          a.args.each do |m|
            k = matches(m, restriction, nil)
            all_compat = false unless k.compatible?
            all_incompat = false unless k.incompatible?
            return Compatibility::Unknown if !all_compat && !all_incompat
          end
        end
        return Compatibility::Compatible if all_compat
        return Compatibility::Incompatible if all_incompat
        return Compatibility::Unknown
      end
      if r.kind.union?
        return r.args.reduce(Compatibility::Incompatible) { |acc, m| acc.best(matches(actual, m, literal)) }
      end
      # Autocasting (skipped in exact passes): numbers, and `:sym` literals
      # to enums.
      if @cast && r.kind.named? && a.kind.named?
        return Compatibility::Compatible if autocast?(a, r, literal)
        return Compatibility::Compatible if literal.try(&.symbol_node?) && map[r.def_id.not_nil!].kind.enum?
      end
      case r.kind
      when .named?
        rid = r.def_id.not_nil!
        return Compatibility::Compatible if map[rid].full_name == "Object" || (a.kind.metaclass? && map[rid].full_name == "Class")
        if a.kind.metaclass? && map[rid].kind.module?
          inner = @table[a.args[0]]
          if inner.kind.named? && (inner_id = inner.def_id)
            best = Compatibility::Incompatible
            map.superclass_chain(inner_id).each do |tid|
              map.extends(tid).each do |ext|
                k = nominal(ext, EMPTY_ARGS, rid, r.args)
                best = best.best(k)
                return Compatibility::Compatible if best.compatible?
              end
            end
            return best unless best.incompatible?
          end
        end
        aid = def_of(a) || return Compatibility::Incompatible
        nominal(aid, a.kind.named? ? a.args : EMPTY_ARGS, rid, r.args)
      when .metaclass?
        return Compatibility::Incompatible unless a.kind.metaclass?
        without_cast { matches(a.args[0], r.args[0], nil) }
      when .tuple?
        return Compatibility::Incompatible unless a.kind.tuple?
        return Compatibility::Incompatible unless a.args.size == r.args.size
        acc = Compatibility::Compatible
        without_cast do
          a.args.size.times do |i|
            acc = acc.worst(matches(a.args[i], r.args[i], nil))
            return acc if acc.incompatible?
          end
        end
        acc
      when .named_tuple?
        return Compatibility::Incompatible unless a.kind.named_tuple?
        return Compatibility::Incompatible unless a.names.size == r.names.size
        acc = Compatibility::Compatible
        without_cast do
          r.names.each_with_index do |rname, i|
            j = a.names.index(rname)
            return Compatibility::Incompatible unless j
            acc = acc.worst(matches(a.args[j], r.args[i], nil))
            return acc if acc.incompatible?
          end
        end
        acc
      when .proc?
        return Compatibility::Incompatible unless a.kind.proc?
        return Compatibility::Incompatible unless a.args.size == r.args.size
        acc = Compatibility::Compatible
        without_cast do
          (0...(a.args.size - 1)).each do |i|
            acc = acc.worst(matches(a.args[i], r.args[i], nil))
            return acc if acc.incompatible?
          end
          a_ret = a.args.last
          r_ret = r.args.last
          unless @table[a_ret].kind.no_return? || r_ret == @table.void || @table.nil_type?(r_ret)
            acc = acc.worst(matches(a_ret, r_ret, nil))
          end
        end
        acc
      when .number?
        a.kind.number? && a.number == r.number ? Compatibility::Compatible : Compatibility::Incompatible
      else
        Compatibility::Unknown
      end
    end

    private def nominal(aid : Semantics::TypeId, aargs : Array(TyId), rid : Semantics::TypeId, rargs : Array(TyId)) : Compatibility
      if aid == rid
        return Compatibility::Compatible if rargs.empty? || aargs.empty?
        return Compatibility::Unknown unless aargs.size == rargs.size
        acc = Compatibility::Compatible
        without_cast do
          aargs.size.times do |i|
            acc = acc.worst(matches(aargs[i], rargs[i], nil))
            return acc if acc.incompatible?
          end
        end
        return acc
      end
      return Compatibility::Incompatible unless map.ancestors(aid).includes?(rid)
      return Compatibility::Compatible if rargs.empty? || rargs.all? { |x| @table[x].kind.type_param? }
      return Compatibility::Unknown if aargs.empty? && !map[aid].type_params.empty?
      r_params = map[rid].type_params
      return Compatibility::Unknown unless r_params.size == rargs.size
      gb = @table.generic_bindings_for(aid, aargs, rid)
      acc = Compatibility::Compatible
      without_cast do
        r_params.each_with_index do |tp_name, i|
          mapped = gb[@table.type_param(tp_name, rid)]? || @table.unknown
          acc = acc.worst(matches(mapped, rargs[i], nil))
          return acc if acc.incompatible?
        end
      end
      acc
    end

    # Nominal type of a structural type (`{Int32}` is a `Tuple`).
    private def def_of(t : Ty) : Semantics::TypeId?
      case t.kind
      when .named?     then t.def_id
      when .metaclass? then map.lookup_path("::Class")
      else                  Types.structural_def(map, t)
      end
    end

    # Number autocasting (autocasting.md, checked against Crystal 1.22):
    # an integer literal casts to any integer or float type, a float
    # literal only to floats (the literal's value is not checked: an
    # out-of-range literal is a compile error that the compiler reports).
    # Other number expressions cast only where no precision is lost:
    # integers to wider integers that hold every value and to floats with
    # enough mantissa, Float32 to Float64.
    def autocast?(a : Ty, r : Ty, literal : Syntax::Kind?) : Bool
      return false if a.def_id == r.def_id
      from = NUMBER_RANKS[map[a.def_id.not_nil!].full_name]? || return false
      to = NUMBER_RANKS[map[r.def_id.not_nil!].full_name]? || return false
      if literal
        return true if literal.integer?
        return to[0] == :float if literal.float_node?
      end
      fk, fbits = from
      tk, tbits = to
      case {fk, tk}
      when {:float, :float} then fbits < tbits
      when {:float, _}      then false
      when {_, :float}      then fbits < (tbits == 32 ? 24 : 53)
      when {:uint, :int}    then fbits < tbits
      when {:int, :uint}    then false
      else                       fbits < tbits
      end
    end

    NUMBER_RANKS = {
      "Int8" => {:int, 8}, "Int16" => {:int, 16}, "Int32" => {:int, 32}, "Int64" => {:int, 64}, "Int128" => {:int, 128},
      "UInt8" => {:uint, 8}, "UInt16" => {:uint, 16}, "UInt32" => {:uint, 32}, "UInt64" => {:uint, 64}, "UInt128" => {:uint, 128},
      "Float32" => {:float, 32}, "Float64" => {:float, 64},
    }
  end
end
