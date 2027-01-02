module Opal::IDE
  class Diagnostics
    RULE_CALL_UNDEFINED_METHOD  = "call.undefined_method"
    RULE_CALL_ARITY             = "call.arity"
    RULE_CALL_UNKNOWN_NAMED_ARG = "call.unknown_named_arg"
    RULE_CALL_MISSING_NAMED_ARG = "call.missing_named_arg"
    RULE_CALL_NO_OVERLOAD       = "call.no_overload"
    RULE_CALL_UNCOVERED_UNION   = "call.uncovered_union"
    RULE_CALL_PRIVATE_METHOD    = "call.private_method"
    RULE_CALL_PROTECTED_METHOD  = "call.protected_method"

    private CALL_SKIP_NAMES = Set{
      "as", "as?", "is_a?", "nil?", "responds_to?", "not_nil!",
      "typeof", "sizeof", "alignof", "instance_sizeof", "instance_alignof",
      "offsetof", "pointerof", "previous_def", "super", "yield", "raise",
      "debugger", "uninitialized", "out", "asm", "try", "element_type",
      "require", "include", "extend", "record", "getter", "getter?", "getter!",
      "setter", "property", "property?", "property!", "class_getter",
      "class_getter?", "class_getter!", "class_setter", "class_property",
      "class_property?", "class_property!", "forward_missing_to", "allocate",
    }

    private def check_calls : Nil
      want_undef = @options.rule_enabled?(RULE_CALL_UNDEFINED_METHOD, tier: 4)
      want_arity = @options.rule_enabled?(RULE_CALL_ARITY, tier: 4)
      want_unknown_named = @options.rule_enabled?(RULE_CALL_UNKNOWN_NAMED_ARG, tier: 4)
      want_missing_named = @options.rule_enabled?(RULE_CALL_MISSING_NAMED_ARG, tier: 4)
      want_no_overload = @options.rule_enabled?(RULE_CALL_NO_OVERLOAD, tier: 4)
      want_union = @options.rule_enabled?(RULE_CALL_UNCOVERED_UNION, tier: 4)
      want_priv = @options.rule_enabled?(RULE_CALL_PRIVATE_METHOD, tier: 4)
      want_prot = @options.rule_enabled?(RULE_CALL_PROTECTED_METHOD, tier: 4)
      return unless want_undef || want_arity || want_unknown_named || want_missing_named ||
                    want_no_overload || want_union || want_priv || want_prot

      typing = resolve_typing
      bodies = resolve_bodies
      map = typing.def_map
      table = typing.table
      has_object = !@index.project.stdlib_dir.nil? && map.program.types.has_key?("Object")

      macro_call_ranges = collect_decl_macro_call_ranges
      # The file body precedes the method bodies. Each is independently
      # retryable, including the top-level macro exclusion logic.
      check_methods(include_file: true) do |node, diags, audit|
        body = node ? bodies.of_def(node) : bodies.file_body
        next if !node && body.exprs.empty?
        check_body_calls(
          body, typing, map, table, diags, audit,
          skip_ranges: node ? nil : macro_call_ranges,
          is_file_body: node.nil?,
          has_object: has_object,
          want_undef: want_undef,
          want_arity: want_arity,
          want_unknown_named: want_unknown_named,
          want_missing_named: want_missing_named,
          want_no_overload: want_no_overload,
          want_union: want_union,
          want_priv: want_priv,
          want_prot: want_prot,
        )
      end
      @observed_calls.each do |call|
        check do |diags, audit|
          check_body_calls(call.body, typing, map, table, diags, audit,
            skip_ranges: nil, is_file_body: false, has_object: has_object,
            want_undef: true, want_arity: false, want_unknown_named: false,
            want_missing_named: false, want_no_overload: false, want_union: false,
            want_priv: false, want_prot: false, args: call.args)
        end
      end
    end

    private record ObservedCall, body : HIR::Body, args : Array(Types::TyId)
    @observed_calls = [] of ObservedCall
    private MAX_OBSERVED_CALLS = 16

    # Only direct file statements witness instantiation. A call inside a
    # dormant method, conditional or block cannot justify a diagnostic.
    private def observed_calls(body, res, typing, skip_ranges, audit) : Array(ObservedCall)
      calls = [] of ObservedCall
      return calls if @state.tree.has_error? || @index.isolated_project_file?(@state.id)
      table = typing.table
      map = typing.def_map
      nodes = nil
      body.expr(body.root).children.each do |id|
        Cooperative.checkpoint
        e = body.expr(id)
        next unless e.kind.call? && !e.block && !res.builtin_typed?(id)
        next if skip_ranges.try(&.any? { |r| r.covers?(e.range) })
        dispatch = res.resolutions[id]? || next
        next unless dispatch.complete? && dispatch.kind.unique? && dispatch.candidates.size == 1
        c = dispatch.candidates.first
        site = c.match.site
        next unless site.file == @state.id && site.item.kind.def? && site.item.origin.source? && !site.item.expansion
        sig = c.signature || next
        next unless sig.params.any? { |p| p.kind.positional? && !p.restriction }
        next unless c.structural.compatible? && c.compat.compatible? && !sig.is_abstract && sig.free_vars.empty?
        next unless sig.params.all? { |p| p.kind.positional? && p.name.try { |name| !name.starts_with?('@') } }
        next unless c.omitted_params.empty? && c.arg_types.size == sig.params.size
        owner = c.match.owner
        unless owner == Semantics::DefMap::PROGRAM
          self_t = table[c.self_type]
          self_t = table[self_t.args.first] if self_t.kind.metaclass?
          next unless self_t.def_id == owner && !self_t.virtual && map[owner].type_params.empty?
          next if map[owner].kind.module? || map.abstract?(owner)
        end
        args = Array.new(sig.params.size, table.unknown)
        (c.arg_params + c.named_params).each_with_index do |pi, i|
          args[pi] = c.effective_arg_type(i) || table.unknown if pi
        end
        next unless args.all? { |t| !table[t].kind.union? && concrete_call_receiver?(t, map, table, allow_virtual: false) }
        # A transient audit and the index may use different trees. Only
        # borrow nodes belonging to the checked revision.
        nodes ||= @method_nodes.not_nil!.to_h { |n| {n.range, n} }
        node = nodes[site.item.range]? || next
        callee = resolve_bodies.of_def(node)
        next if calls.any? { |call| call.body == callee && call.args == args }
        next if parameter_calls(callee).empty?
        if calls.size >= MAX_OBSERVED_CALLS
          audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.specialization_budget")
          break
        end
        calls << ObservedCall.new(callee, args)
      end
      calls
    end

    # Only direct reads of an untyped, unreassigned parameter can supply
    # new evidence. A nested receiver could depend on an unmodelled guard.
    private def parameter_calls(body : HIR::Body) : Array(HIR::Expr)
      root = body.expr(body.root)
      return [] of HIR::Expr unless root.kind.seq?
      params = body.bindings.select do |b|
        b.kind.param? && !b.restriction && b.references.none?(&.kind.write?)
      end.map(&.id)
      root.children.compact_map do |id|
        e = body.expr(id)
        next unless e.kind.call?
        recv = e.receiver.try { |rid| body.expr(rid) } || next
        e if recv.kind.local_ref? && params.includes?(recv.binding)
      end
    end

    private def collect_diagnostic_method_defs(root : Syntax::Node) : Array(Syntax::Node)
      nodes = [] of Syntax::Node
      root.walk do |node|
        Cooperative.checkpoint
        case node.kind
        when .macro_def?, .macro_begin?, .macro_for?, .macro_if?, .macro_unless?, .lib_def?, .c_struct_def?, .union_def?, .error?
          next false
        when .method_def?
          unless node.has_error? || Types::Infer.def_body_needs_expansion?(node)
            nodes << node
          end
          next false
        end
        true
      end
      nodes
    end

    @declaration_ranges : Array(TextRange)?

    private def collect_decl_macro_call_ranges : Array(TextRange)
      @declaration_ranges ||= declaration_macro_ranges
    end

    private def declaration_macro_ranges : Array(TextRange)
      items = @index.entry?(@state.id).try(&.items) || Items::Lower.lower(@state.tree)
      ranges = [] of TextRange
      # Lowering records *potential* macro calls, including ordinary T.new.
      map = resolve_typing.def_map
      collect = ->(mc : Items::MacroCall) do
        ns = map.namespace_at(@state.id, mc.range.start)
        owner = mc.receiver.try { |path| map.lookup_path(path, ns, file: @state.id) }
        if mc.builtin || macro_named_in_scope?(mc.name, owner || ns, map)
          ranges << mc.range
        end
      end
      items.macro_calls.each { |mc| collect.call(mc) }
      items.each_item do |it|
        it.macro_calls.each { |mc| collect.call(mc) }
      end
      ranges
    end

    private def check_body_calls(
      body : HIR::Body,
      typing : Typing,
      map : Semantics::DefMap,
      table : Types::TypeTable,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      *,
      skip_ranges : Array(TextRange)?,
      is_file_body : Bool,
      has_object : Bool,
      want_undef : Bool,
      want_arity : Bool,
      want_unknown_named : Bool,
      want_missing_named : Bool,
      want_no_overload : Bool,
      want_union : Bool,
      want_priv : Bool,
      want_prot : Bool,
      args : Array(Types::TyId)? = nil,
    ) : Nil
      res = if args
              typing.infer_specialization(@state, body, args, collect_reads: @reads)
            else
              infer_for_diagnostics(typing, body)
            end
      unless res.complete?
        @complete_reads = false
        audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.incomplete_body")
        return
      end

      # Commit the work list only with the file check. Every specialization
      # then has its own retry boundary and the ordinary body stays generic.
      observations = observed_calls(body, res, typing, skip_ranges, audit) if is_file_body && want_undef && has_object
      expressions = args ? parameter_calls(body) : body.exprs
      expressions.each do |e|
        next unless e.kind.call?
        next if args && !res.resolutions[e.id]?.try(&.kind.unresolved?)
        caller_ns = is_file_body ? map.namespace_at(@state.id, e.range.start) : res.ctx.ns
        name = e.name || next
        nr = e.name_range || next
        next if CALL_SKIP_NAMES.includes?(name) || name.starts_with?('@')
        next if res.builtin_typed?(e.id)
        if sr = skip_ranges
          next if sr.any? { |r| r.covers?(e.range) }
        end

        call_res = res.resolutions[e.id]? || next
        if body.param_defaults.any? { |d| body.expr(d.expr).range.covers?(e.range) }
          audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.lazy_default")
          next
        end
        if (cst = @state.tree.node_at(e.range.start, e.range.end, named: true)) && incomplete_call_syntax?(cst)
          audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.syntax_error")
          next
        end

        # Determine receiver type and whether an explicit non-`self` receiver was written.
        recv_id = e.receiver
        recv_expr = recv_id.try { |id| body.expr(id) }
        recv_t = recv_id.try { |id| res.type_of(id) }
        explicit_non_self = !!(recv_expr && !recv_expr.kind.self?)

        # 1. Visibility checks on resolved calls (`call.private_method`, `call.protected_method`).
        if (want_priv || want_prot) && !call_res.candidates.empty?
          if check_call_visibility(
               e, name, nr, call_res, body, res, map, table, caller_ns,
               explicit_non_self: explicit_non_self, diags: diags, audit: audit,
               want_priv: want_priv, want_prot: want_prot,
             )
            next
          end
        end

        # A bare call can fall back from self to Program. Only diagnose
        # mismatches after checking both visible families and fallback paths.
        unless recv_t
          next unless call_res.kind.name_only? || (call_res.coverage.partial? && !call_res.candidates.empty?)
          unless known_implicit_dispatch?(e, name, caller_ns, call_res, body, res.ctx.self_type, map, table)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.implicit_dispatch")
            next
          end
        end

        # 2. Unresolved method on concrete known receiver (`call.undefined_method`).
        if recv_t && call_res.kind.unresolved?
          next unless want_undef || (name == "new" && want_arity)
          if !call_res.coverage.partial? || !call_res.uncertainty.none?
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.#{call_res.uncertainty.to_s.underscore}")
            next
          end
          unless has_object
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.no_stdlib")
            next
          end
          unless concrete_call_receiver?(recv_t, map, table, allow_virtual: false)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.non_concrete_receiver")
            next
          end
          if receiver_has_fallback?(recv_t, name, map, table)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.receiver_fallback")
            next
          end

          if @index.isolated_project_file?(@state.id)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.isolated_file_view")
            next
          end
          if name == "new" && check_generated_constructor(e, nr, recv_t, body, res, map, table, diags, audit, want_arity, want_no_overload)
            next
          end
          next unless want_undef
          if @index.spec_extension?(@state.id, name)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNDEFINED_METHOD, "calls.spec_extension")
            next
          end
          recv_label = table.to_s(recv_t)
          msg = "undefined method '#{name}' for #{recv_label}"
          if suggestion = suggest_method_name(recv_t, name, map, table, caller_ns, explicit_non_self: explicit_non_self)
            msg = "#{msg}\nDid you mean '#{suggestion}'?"
          end
          audit.record(RuleEvidence::Rejected, RULE_CALL_UNDEFINED_METHOD)
          next if args && diags.any? { |d| d.range == nr && d.code == RULE_CALL_UNDEFINED_METHOD }
          diags << Diagnostic.new(
            range: nr,
            severity: DiagnosticSeverity::Error,
            code: RULE_CALL_UNDEFINED_METHOD,
            message: msg,
          )
          next
        end

        # 3. Name exists on receiver, but no overload matched (`call.arity` / named / `call.no_overload`).
        if call_res.kind.name_only?
          next unless want_arity || want_unknown_named || want_missing_named || want_no_overload
          if recv_t && (!call_res.coverage.partial? || !call_res.uncertainty.none?)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.#{call_res.uncertainty.to_s.underscore}")
            next
          end
          if recv_t
            unless concrete_call_receiver?(recv_t, map, table, allow_virtual: true)
              audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.non_concrete_receiver")
              next
            end
            if receiver_has_fallback?(recv_t, name, map, table)
              audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.receiver_fallback")
              next
            end
            if name == "new" && check_generated_constructor(e, nr, recv_t, body, res, map, table, diags, audit, false, false)
              next
            end
          end
          check_name_only_call(
            e, name, nr, recv_t, call_res, body, res, map, table, diags, audit,
            want_arity: want_arity,
            want_unknown_named: want_unknown_named,
            want_missing_named: want_missing_named,
            want_no_overload: want_no_overload,
          )
          next
        end

        # 4. Partial union coverage (`call.uncovered_union`).
        if call_res.coverage.partial? && call_res.uncertainty.none? && !call_res.candidates.empty?
          next unless want_union
          unless recv_t && table[recv_t].kind.union?
            known_dispatch = !recv_t || (concrete_call_receiver?(recv_t, map, table, allow_virtual: false) &&
                                         !receiver_has_fallback?(recv_t, name, map, table))
            if known_dispatch && !@index.isolated_project_file?(@state.id) &&
               (missing = uncovered_argument(e, call_res, body, res, map, table))
              diags << Diagnostic.new(range: nr, severity: DiagnosticSeverity::Error,
                code: RULE_CALL_UNCOVERED_UNION,
                message: "no overload of '#{name}' accepts union member #{table.to_s(missing)}")
              audit.record(RuleEvidence::Rejected, RULE_CALL_UNCOVERED_UNION)
              next
            end
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNCOVERED_UNION, "calls.partial_non_union")
            next
          end
          unless concrete_call_receiver?(recv_t, map, table, allow_virtual: false)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNCOVERED_UNION, "calls.non_concrete_union")
            next
          end
          if receiver_has_fallback?(recv_t, name, map, table)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNCOVERED_UNION, "calls.union_fallback")
            next
          end

          if @index.isolated_project_file?(@state.id)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNCOVERED_UNION, "calls.isolated_file_view")
            next
          end
          # A restriction bounds permitted instantiations. It doesn't mean
          # every member actually reaches this method at any call site.
          unless recv_expr && witnessed_union?(body, recv_expr)
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNCOVERED_UNION, "calls.unproven_union")
            next
          end
          uncovered = uncovered_union_members(recv_t, name, map, table)
          if uncovered.empty?
            audit.record(RuleEvidence::Incomplete, RULE_CALL_UNCOVERED_UNION, "calls.uncovered_member_unknown")
            next
          end

          first_uncovered = table.to_s(uncovered.first)
          diags << Diagnostic.new(
            range: nr,
            severity: DiagnosticSeverity::Error,
            code: RULE_CALL_UNCOVERED_UNION,
            message: "undefined method '#{name}' for #{first_uncovered} (compile-time type is #{table.to_s(recv_t)})",
          )
          audit.record(RuleEvidence::Rejected, RULE_CALL_UNCOVERED_UNION)
          next
        end

        audit.record(RuleEvidence::Accepted, RULE_CALL_UNDEFINED_METHOD)
      end
      @observed_calls = observations if observations
    end

    # Crystal can retry lookup in Program after a failed instance or
    # file-private match. Blocks can also rebind self through `with ... yield`.
    # Require all visible declarations to be represented in the resolution.
    private def known_implicit_dispatch?(e, name, caller_ns, resolution, body, self_type, map, table) : Bool
      program = Semantics::DefMap::PROGRAM
      family = resolution.family
      return false if family.empty? || family.any? { |m| !m.site.item.kind.def? }
      return false if has_method_missing?(map, program, class_side: false)
      if map.declarations_incomplete?(program)
        # External tools could emit arbitrary code. Check visible defs only,
        # never absence or partial union coverage. A different failure or a
        # truncated overload search still makes this evidence unusable.
        return false unless map.unrelated_program_generators?(name)
        return false unless resolution.kind.name_only? || (resolution.kind.unique? && !resolution.coverage.partial?)
        return false if family.size > Types::CallResolver::MAX_CANDIDATES
        unless resolution.uncertainty.none?
          return false unless resolution.uncertainty.incomplete_declarations? && family.all? { |m| m.owner == program }
        end
      elsif !resolution.coverage.partial? || !resolution.uncertainty.none?
        return false
      end
      represented = ->(site : Semantics::Site) { family.any? { |m| m.site.item.same?(site.item) } }
      return false unless map.lookup_member(program, name).all? do |site|
                            (site.item.visibility.private? && site.file != @state.id) || represented.call(site)
                          end
      unless e.global?
        return false if e.syntax.implicit_object_call? || body.scope(e.scope).kind.block?
        unless caller_ns == program
          # Crystal retries Program only after self lookup fails. A missing
          # family on either side is not evidence against the other side.
          return false unless concrete_call_receiver?(self_type, map, table, allow_virtual: true)
          return false if receiver_has_fallback?(self_type, name, map, table)
          t = table[self_type]
          class_side = t.kind.metaclass?
          owner = class_side ? table[t.args[0]] : t
          return false unless owner.kind.named? && owner.def_id == caller_ns
          # This body may run on a subtype with additional overloads.
          return false if map.abstract?(caller_ns) || !map.subtypes(caller_ns).empty?
          return false if name == "new" && class_side
          if class_side
            return false unless map.lookup_class_member(caller_ns, name).all? { |site, _| represented.call(site) }
            if cls = map.program.types["Class"]?
              return false unless map.lookup_member(cls, name).all? { |site| represented.call(site) }
            end
          else
            return false unless map.lookup_member(caller_ns, name).all? { |site| represented.call(site) }
          end
          return true
        end
      end
      family.all? { |m| m.owner == program }
    end

    # Checks `call.private_method` and `call.protected_method` on resolved calls.
    # Returns true if a visibility diagnostic was emitted.
    private def check_call_visibility(
      e : HIR::Expr,
      name : String,
      nr : TextRange,
      call_res : Types::CallResolution,
      body : HIR::Body,
      res : Types::InferResult,
      map : Semantics::DefMap,
      table : Types::TypeTable,
      caller_ns : Semantics::TypeId,
      *,
      explicit_non_self : Bool,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      want_priv : Bool,
      want_prot : Bool,
    ) : Bool
      cands = call_res.candidates
      return false if cands.empty?
      # Only enforce on real `def` candidates (macros follow separate macro lookup rules).
      return false unless cands.all?(&.item.kind.def?)

      if want_priv && explicit_non_self && cands.all?(&.item.visibility.private?)
        # Skip if any other overload in `family` is non-private (conservative on ambiguous unions).
        if call_res.family.any? { |m| m.site.item.kind.def? && !m.site.item.visibility.private? }
          return false
        end
        recv_label = e.receiver.try { |rid| table.to_s(res.type_of(rid)) } || "receiver"
        first = cands.first.match.site
        diags << Diagnostic.new(
          range: nr,
          severity: DiagnosticSeverity::Error,
          code: RULE_CALL_PRIVATE_METHOD,
          message: "private method '#{name}' called for #{recv_label}",
          related: [DiagnosticRelated.new(first.file, first.item.name_range, "private method '#{name}' defined here")],
        )
        audit.record(RuleEvidence::Rejected, RULE_CALL_PRIVATE_METHOD)
        return true
      end

      if want_prot && cands.all?(&.item.visibility.protected?)
        # Protected access is allowed if ANY candidate's declaring owner grants access from `caller_ns`.
        allowed = cands.any? do |c|
          owner = c.match.owner
          map.has_protected_access_to?(caller_ns, owner)
        end
        return false if allowed
        # Skip if a public overload with the same name exists in the family.
        return false if call_res.family.any? { |m| m.site.item.kind.def? && m.site.item.visibility.public? }

        recv_label = if rid = e.receiver
                       table.to_s(res.type_of(rid))
                     else
                       caller_ns == Semantics::DefMap::PROGRAM ? "<Program>" : map[caller_ns].full_name
                     end
        first = cands.first.match.site
        diags << Diagnostic.new(
          range: nr,
          severity: DiagnosticSeverity::Error,
          code: RULE_CALL_PROTECTED_METHOD,
          message: "protected method '#{name}' called for #{recv_label}",
          related: [DiagnosticRelated.new(first.file, first.item.name_range, "protected method '#{name}' defined here")],
        )
        audit.record(RuleEvidence::Rejected, RULE_CALL_PROTECTED_METHOD)
        return true
      end

      false
    end

    # Checks whether every runtime member of *recv_t* is concrete, known, non-lib,
    # non-module, non-abstract, and has complete declarations in `DefMap`.
    private def concrete_call_receiver?(
      recv_t : Types::TyId,
      map : Semantics::DefMap,
      table : Types::TypeTable,
      *,
      allow_virtual : Bool,
    ) : Bool
      return false if table.unknown?(recv_t) || recv_t == table.no_return || recv_t == table.pending
      return false if map.stats.any_capped?

      ok = true
      table.each_member(recv_t) do |member|
        t = table[member]
        case t.kind
        when .unknown?, .pending?, .no_return?, .type_param?, .void?, .number?
          ok = false
          break
        when .named?
          id = t.def_id
          unless id
            ok = false
            break
          end
          info = map[id]
          if info.kind.module? || info.kind.lib? || info.kind.c_struct? || info.kind.c_union? ||
             info.kind.type_def? || info.kind.annotation? || info.kind.program? ||
             map.abstract?(id) || (!allow_virtual && t.virtual) ||
             map.declarations_incomplete?(id)
            ok = false
            break
          end
          # Generic type arguments containing TypeParam/Unknown can make methods
          # conditional or unresolvable; allow container checks only if concrete.
          if t.args.any? { |a| contains_type_param?(a, table) }
            ok = false
            break
          end
        when .metaclass?
          inner = table[t.args[0]]
          unless inner.kind.named? && (id = inner.def_id)
            ok = false
            break
          end
          info = map[id]
          if info.kind.module? || info.kind.lib? || info.kind.c_struct? || info.kind.c_union? ||
             info.kind.type_def? || info.kind.annotation? || info.kind.program? ||
             (!allow_virtual && (inner.virtual || map.abstract?(id))) ||
             map.declarations_incomplete?(id, class_side: true)
            ok = false
            break
          end
        when .tuple?, .named_tuple?, .proc?
          if t.args.any? { |a| contains_type_param?(a, table) }
            ok = false
            break
          end
          if sid = Types.structural_def(map, t)
            if map.declarations_incomplete?(sid)
              ok = false
              break
            end
          else
            ok = false
            break
          end
        else
          ok = false
          break
        end
      end
      ok
    end

    private def contains_type_param?(ty_id : Types::TyId, table : Types::TypeTable, depth : Int32 = 0) : Bool
      return true if depth > 6
      t = table[ty_id]
      return true if t.kind.type_param?
      t.args.any? { |a| contains_type_param?(a, table, depth + 1) }
    end

    # True when any member of *recv_t* defines `method_missing` / `forward_missing_to`
    # or is a compiler-special type for *name* (`Proc#call`/`[]`/`arity`, `Enum#value`,
    # `Tuple`/`NamedTuple` indexers).
    private def receiver_has_fallback?(
      recv_t : Types::TyId,
      name : String,
      map : Semantics::DefMap,
      table : Types::TypeTable,
    ) : Bool
      fallback = false
      table.each_member(recv_t) do |member|
        t = table[member]
        case t.kind
        when .named?
          id = t.def_id.not_nil!
          if has_method_missing?(map, id, class_side: false)
            fallback = true
            break
          end
          if map[id].kind.enum? && name == "value"
            fallback = true
            break
          end
        when .metaclass?
          inner = table[t.args[0]]
          if inner.kind.named? && (id = inner.def_id)
            if has_method_missing?(map, id, class_side: true)
              fallback = true
              break
            end
            # `Class` / metaclass `.new` on abstract types or classes with custom allocate/macro new.
            if name == "new" && map.abstract?(id)
              fallback = true
              break
            end
          end
        when .proc?
          if name.in?("call", "[]", "arity")
            fallback = true
            break
          end
        when .tuple?, .named_tuple?
          if name.in?("[]", "[]?", "at", "size", "first", "last", "keys", "values")
            fallback = true
            break
          end
        end
      end
      fallback
    end

    private def has_method_missing?(map : Semantics::DefMap, id : Semantics::TypeId, *, class_side : Bool) : Bool
      if class_side
        return true unless map.lookup_class_member(id, "method_missing").empty?
        if cls = map.program.types["Class"]?
          return true unless map.lookup_member(cls, "method_missing").empty?
        end
        false
      else
        !map.lookup_member(id, "method_missing").empty?
      end
    end

    # For a single union dimension, check which alternatives are absent
    # from every winning overload. Never infer a missing combination from
    # independent projections of several argument unions.
    private def uncovered_argument(e, resolution, body, res, map, table) : Types::TyId?
      args = e.children + e.named_args.map(&.[1])
      return if body.setter_argument(e) || e.block
      return if args.any? { |id| body.expr(id).kind.splat? || body.expr(id).kind.double_splat? }
      unions = args.each_index.select { |i| table[res.type_of(args[i])].kind.union? }.to_a
      return unless unions.size == 1
      index = unions.first
      return unless witnessed_union?(body, body.expr(args[index]))
      ty = res.type_of(args[index])
      return if incomplete_type?(ty, table) || abstract_argument?(ty, map, table)
      resolver = Types::CallResolver.new(table)
      table.members(ty).find do |member|
        resolution.candidates.all? do |c|
          matched = c.matched_arg_types[index]?
          matched && c.compat.compatible? && resolver.matches_exactly(member, matched).incompatible?
        end
      end
    end

    # A summary can overapproximate even an annotated return (e.g. a fetch
    # with a non-nil default). Require a union produced in this body.
    private def witnessed_union?(body : HIR::Body, expr : HIR::Expr) : Bool
      if bid = expr.binding
        assignment = body.first_assign_expr(bid) || return false
        rhs = assignment.children[1]? || return false
        expr = body.expr(rhs)
      end
      expr.kind.if? || expr.kind.unless? || expr.kind.case? ||
        (expr.kind.call? && expr.name.in?("as", "as?"))
    end

    private def abstract_argument?(id : Types::TyId, map : Semantics::DefMap, table : Types::TypeTable) : Bool
      t = table[id]
      return true if t.virtual
      if tid = t.def_id
        return true if map.abstract?(tid) || map[tid].kind.module?
      end
      t.args.any? { |arg| abstract_argument?(arg, map, table) }
    end

    # Site-less constructors are invisible to the ordinary overload family.
    private def check_generated_constructor(e, nr, recv_t, body, res, map, table, diags, audit, want_arity, want_no_overload) : Bool
      recv = table[recv_t]
      return false unless recv.kind.metaclass?
      id = table[recv.args[0]].def_id || return false
      info = map[id]
      return false unless info.kind.enum? || Types::Constructors.of(map, id).any?(&.site.nil?)
      expected = info.kind.enum? ? 1 : 0
      if e.block || e.children.any? { |c| body.expr(c).kind.splat? || body.expr(c).kind.double_splat? }
        audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.hidden_arity")
        return true
      end
      args = e.children + e.named_args.map(&.[1])
      if args.size != expected || e.named_args.any? { |pair| pair[0] != "value" }
        return false unless res.resolutions[e.id].kind.unresolved?
        if want_arity
          diags << Diagnostic.new(range: nr, severity: DiagnosticSeverity::Error, code: RULE_CALL_ARITY,
            message: "wrong arguments for '#{info.full_name}.new' (given #{args.size}, expected #{expected})")
          audit.record(RuleEvidence::Rejected, RULE_CALL_ARITY)
        end
        return true
      end
      if info.kind.enum?
        site = info.sites.find { |s| s.item.header.try(&.base_type) }
        base = site.try(&.item.header.try(&.base_type)) || "Int32"
        restriction = Types::TypeExprParser.parse(base, table, info.namespace || Semantics::DefMap::PROGRAM, file: site.try(&.file))
        arg = body.expr(args.first)
        actual = res.type_of(arg.id)
        fit = Types::CallResolver.new(table).matches(actual, restriction, arg.kind.literal? ? arg.syntax : nil)
        if fit.incompatible?
          return false unless res.resolutions[e.id].kind.unresolved?
          if want_no_overload
            diags << Diagnostic.new(range: nr, severity: DiagnosticSeverity::Error, code: RULE_CALL_NO_OVERLOAD,
              message: "no overload matches '#{info.full_name}.new' with type #{table.to_s(actual)}")
            audit.record(RuleEvidence::Rejected, RULE_CALL_NO_OVERLOAD)
          end
          return true
        elsif fit.unknown?
          audit.record(RuleEvidence::Incomplete, RULE_CALL_NO_OVERLOAD, "calls.unknown_arg_type")
          return true
        end
      end
      audit.record(RuleEvidence::Accepted, RULE_CALL_ARITY)
      true
    end

    # Diagnoses a `ResolutionKind::NameOnly` call (methods with this name exist,
    # none matched, `Coverage::Partial`, `UncertaintyReason::None`).
    private def check_name_only_call(
      e : HIR::Expr,
      name : String,
      nr : TextRange,
      recv_t : Types::TyId?,
      call_res : Types::CallResolution,
      body : HIR::Body,
      res : Types::InferResult,
      map : Semantics::DefMap,
      table : Types::TypeTable,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      *,
      want_arity : Bool,
      want_unknown_named : Bool,
      want_missing_named : Bool,
      want_no_overload : Bool,
    ) : Nil
      call_label = recv_t ? "#{table.to_s(recv_t)}##{name}" : name
      family = call_res.family
      return if family.empty?
      # Abstain if any candidate in the family is a macro or lacks a parsed signature.
      if family.any? { |m| m.site.item.kind.macro? || m.site.item.signature.nil? }
        audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.macro_or_nosig_family")
        return
      end

      # Check whether the call has splats or double-splats (arity hidden).
      has_splat = e.children.any? { |c| k = body.expr(c).kind; k.splat? || k.double_splat? }
      if has_splat
        audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, "calls.hidden_arity")
        return
      end

      setter = body.setter_argument(e)
      pos_count = e.children.size + (setter ? 1 : 0)
      named_keys = e.named_args.map(&.[0])
      has_block = !e.block.nil?

      # Classify structural fit across the family.
      structural_errors = [] of {String, String}
      any_structural_fit = false
      family.each do |m|
        sig = m.site.item.signature.not_nil!
        err = classify_def_structural_mismatch(m.site, sig, name, pos_count, named_keys, has_block, map)
        if err.nil?
          any_structural_fit = true
          break
        elsif err[0] == "incomplete"
          audit.record(RuleEvidence::Incomplete, RULE_CALL_ARITY, err[1])
          return
        else
          structural_errors << err
        end
      end

      related = family.first(4).map do |m|
        owner_name = map[m.owner].full_name
        label = owner_name.empty? ? "#{m.site.item.name}#{m.site.item.signature}" : "#{owner_name}##{m.site.item.name}#{m.site.item.signature}"
        DiagnosticRelated.new(m.site.file, m.site.item.name_range, "overload: #{label}")
      end

      if !any_structural_fit && !structural_errors.empty?
        # Every overload failed structurally (arity / unknown named arg / missing named arg).
        code, msg = if family.size == 1
                      structural_errors.first
                    elsif structural_errors.all? { |(c, _)| c == RULE_CALL_UNKNOWN_NAMED_ARG }
                      structural_errors.first
                    elsif structural_errors.all? { |(c, _)| c == RULE_CALL_MISSING_NAMED_ARG }
                      structural_errors.first
                    else
                      {RULE_CALL_ARITY, "wrong number of arguments for '#{call_label}' (given #{pos_count})"}
                    end

        return if code == RULE_CALL_ARITY && !want_arity
        return if code == RULE_CALL_UNKNOWN_NAMED_ARG && !want_unknown_named
        return if code == RULE_CALL_MISSING_NAMED_ARG && !want_missing_named
        diags << Diagnostic.new(
          range: nr,
          severity: DiagnosticSeverity::Error,
          code: code,
          message: msg,
          related: related,
        )
        audit.record(RuleEvidence::Rejected, code)
        return
      end

      # At least one overload fit structurally -> type-restriction mismatch (`call.no_overload`).
      return unless want_no_overload
      # Require every argument type to be completely concrete and known (no Unknown / TypeParam / Pending).
      arg_types = e.children.map { |c| res.type_of(c) } + e.named_args.map { |(_, v)| res.type_of(v) }
      arg_types << (setter[0].try { |id| res.type_of(id) } || table.unknown) if setter
      if arg_types.any? { |t| abstract_argument?(t, map, table) }
        audit.record(RuleEvidence::Incomplete, RULE_CALL_NO_OVERLOAD, "calls.abstract_or_virtual_arg")
        return
      end
      if arg_types.any? { |t| incomplete_type?(t, table) }
        audit.record(RuleEvidence::Incomplete, RULE_CALL_NO_OVERLOAD, "calls.unknown_arg_type")
        return
      end
      # Skip if any overload has `forall` free vars or generic type params (conservative against complex generic unification).
      if family.any? { |m| s = m.site.item.signature.not_nil!; !s.free_vars.empty? || !map[m.owner].type_params.empty? }
        audit.record(RuleEvidence::Incomplete, RULE_CALL_NO_OVERLOAD, "calls.generic_overload")
        return
      end

      # A nil narrowed from an overapproximate summary in an unreachable
      # branch is not proof of a mismatched argument.
      if (e.children + e.named_args.map(&.[1])).any? { |c| table.nil_type?(res.type_of(c)) && !body.expr(c).kind.literal? }
        audit.record(RuleEvidence::Incomplete, RULE_CALL_NO_OVERLOAD, "calls.inferred_nil")
        return
      end
      arg_desc = arg_types.map { |t| table.to_s(t) }.join(", ")
      diags << Diagnostic.new(
        range: nr,
        severity: DiagnosticSeverity::Error,
        code: RULE_CALL_NO_OVERLOAD,
        message: "no overload matches '#{call_label}' with type#{arg_types.size == 1 ? "" : "s"} (#{arg_desc})",
        related: related,
      )
      audit.record(RuleEvidence::Rejected, RULE_CALL_NO_OVERLOAD)
    end

    # Returns `{code, message}` if the call cannot structurally bind to *sig*,
    # `{"incomplete", reason}` if block-yield status cannot be proven, or `nil` if it fits.
    private def classify_def_structural_mismatch(
      site : Semantics::Site,
      sig : Items::Signature,
      name : String,
      pos_count : Int32,
      named_keys : Array(String),
      has_block : Bool,
      map : Semantics::DefMap,
    ) : {String, String}?
      params = sig.params
      requires_block = sig.requires_block?
      if has_block && !requires_block
        # A def without `&block` may still accept a block if its body yields;
        # abstain unless we know the call failed for a non-block reason too.
        return {"incomplete", "calls.block_yield_unknown"}
      elsif !has_block && requires_block
        return {RULE_CALL_ARITY, "'#{name}' is expected to be invoked with a block, but no block was given"}
      end

      pre_splat = [] of Items::Param
      post_splat = [] of Items::Param
      saw_splat = false
      splat_named = false
      has_double_splat = false

      params.each do |p|
        case p.kind
        when .block?
          next
        when .splat?
          saw_splat = true
          splat_named = !p.name.nil?
        when .double_splat?
          has_double_splat = true
        when .positional?
          saw_splat ? (post_splat << p) : (pre_splat << p)
        end
      end

      if !splat_named && pos_count > pre_splat.size
        min_req = pre_splat.count(&.default.nil?)
        expected = min_req == pre_splat.size ? "#{pre_splat.size}" : "#{min_req}..#{pre_splat.size}"
        return {RULE_CALL_ARITY, "wrong number of arguments for '#{name}' (given #{pos_count}, expected #{expected})"}
      end

      bound_pos = Math.min(pos_count, pre_splat.size)
      remaining = named_keys.dup

      bound_pos.times do |i|
        if (cname = pre_splat[i].call_name) && remaining.includes?(cname)
          return {RULE_CALL_ARITY, "argument for parameter '#{cname}' already specified"}
        end
      end

      (bound_pos...pre_splat.size).each do |i|
        p = pre_splat[i]
        cname = p.call_name
        if cname && (idx = remaining.index(cname))
          remaining.delete_at(idx)
        elsif p.default.nil?
          min_req = pre_splat.count(&.default.nil?)
          expected = if splat_named
                       "#{min_req}+"
                     elsif min_req == pre_splat.size
                       "#{pre_splat.size}"
                     else
                       "#{min_req}..#{pre_splat.size}"
                     end
          return {RULE_CALL_ARITY, "wrong number of arguments for '#{name}' (given #{pos_count}, expected #{expected})"}
        end
      end

      post_splat.each do |p|
        cname = p.call_name
        if cname && (idx = remaining.index(cname))
          remaining.delete_at(idx)
        elsif p.default.nil?
          return {RULE_CALL_MISSING_NAMED_ARG, "missing argument: #{cname || p.name}"}
        end
      end

      if !remaining.empty? && !has_double_splat
        return {RULE_CALL_UNKNOWN_NAMED_ARG, "no parameter named '#{remaining.first}'"}
      end

      nil
    end

    private def uncovered_union_members(
      recv_t : Types::TyId,
      name : String,
      map : Semantics::DefMap,
      table : Types::TypeTable,
    ) : Array(Types::TyId)
      missing = [] of Types::TyId
      table.each_member(recv_t) do |member|
        t = table[member]
        found = case t.kind
                when .named?
                  id = t.def_id.not_nil!
                  !map.lookup_member(id, name).select { |s| s.item.kind.def? || s.item.kind.macro? }.empty?
                when .metaclass?
                  inner = table[t.args[0]]
                  if inner.kind.named? && (id = inner.def_id)
                    (name == "new" && (map[id].kind.enum? || !Types::Constructors.of(map, id).empty?)) || !map.lookup_class_member(id, name).empty? ||
                      map.program.types["Class"]?.try { |c| !map.lookup_member(c, name).empty? } || false
                  else
                    true
                  end
                when .tuple?, .named_tuple?, .proc?
                  if sid = Types.structural_def(map, t)
                    !map.lookup_member(sid, name).empty?
                  else
                    true
                  end
                else
                  true
                end
        missing << member unless found
      end
      missing
    end

    # -- Levenshtein "Did you mean '...'?" suggestion -------------------------

    private def suggest_method_name(
      recv_t : Types::TyId,
      typo : String,
      map : Semantics::DefMap,
      table : Types::TypeTable,
      caller_ns : Semantics::TypeId,
      *,
      explicit_non_self : Bool,
    ) : String?
      return nil if typo.size < 2 || typo.size > 48
      # Only suggest when receiver has a single concrete type (not a union).
      t = table[recv_t]
      names = Set(String).new
      case t.kind
      when .named?
        id = t.def_id || return nil
        map.ancestors(id).each do |anc|
          allow_prot = caller_ns != Semantics::DefMap::PROGRAM && map.has_protected_access_to?(caller_ns, anc)
          map[anc].members.each do |key, sites|
            next if key.starts_with?("self.") || key == "initialize"
            if sites.any? { |s| s.item.kind.def? && (!s.item.visibility.private? || !explicit_non_self) && (!s.item.visibility.protected? || allow_prot) }
              names << key
            end
          end
        end
      when .metaclass?
        inner = table[t.args[0]]
        return nil unless inner.kind.named? && (id = inner.def_id)
        map.superclass_chain(id).each do |tid|
          allow_prot = caller_ns != Semantics::DefMap::PROGRAM && map.has_protected_access_to?(caller_ns, tid)
          map[tid].members.each do |key, sites|
            next unless key.starts_with?("self.")
            mname = key.lchop("self.")
            if sites.any? { |s| s.item.kind.def? && (!s.item.visibility.private? || !explicit_non_self) && (!s.item.visibility.protected? || allow_prot) }
              names << mname
            end
          end
          map.extends(tid).each do |ext|
            map.ancestors(ext).each do |anc|
              map[anc].members.each do |key, sites|
                next if key.starts_with?("self.") || key == "initialize"
                if sites.any? { |s| s.item.kind.def? && !s.item.visibility.private? }
                  names << key
                end
              end
            end
          end
        end
      else
        return nil
      end

      max_dist = typo.size <= 3 ? 1 : 2
      best : String? = nil
      best_dist = max_dist + 1
      tied = false
      names.each do |cand|
        next if cand == typo || (cand.size - typo.size).abs > max_dist
        d = levenshtein(typo, cand, max_dist)
        next if d > max_dist
        if d < best_dist
          best = cand
          best_dist = d
          tied = false
        elsif d == best_dist
          tied = true
        end
      end
      tied ? nil : best
    end

    private def levenshtein(a : String, b : String, limit : Int32) : Int32
      ab = a.to_slice
      bb = b.to_slice
      m = ab.size
      n = bb.size
      return limit + 1 if (m - n).abs > limit
      prev = Array(Int32).new(n + 1) { |j| j }
      curr = Array(Int32).new(n + 1, 0)
      m.times do |i|
        curr[0] = i + 1
        row_min = curr[0]
        n.times do |j|
          cost = ab[i] == bb[j] ? 0 : 1
          v = Math.min(Math.min(prev[j + 1] + 1, curr[j] + 1), prev[j] + cost)
          curr[j + 1] = v
          row_min = v if v < row_min
        end
        return limit + 1 if row_min > limit
        prev, curr = curr, prev
      end
      prev[n]
    end
  end
end
