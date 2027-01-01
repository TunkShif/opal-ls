module Opal::IDE
  class Diagnostics
    RULE_RETURN_MISMATCH = "type.return_mismatch"
    RULE_ASSIGN_MISMATCH = "type.assign_mismatch"
    RULE_GENERIC_ARITY   = "type.generic_arity"

    private def check_types : Nil
      returns = @options.rule_enabled?(RULE_RETURN_MISMATCH, tier: 5)
      assigns = @options.rule_enabled?(RULE_ASSIGN_MISMATCH, tier: 5)
      generics = @options.rule_enabled?(RULE_GENERIC_ARITY, tier: 5)
      return unless returns || assigns || generics

      typing = resolve_typing
      map = typing.def_map
      if map.stats.any_capped? || @index.isolated_project_file?(@state.id)
        check do |_, audit|
          audit.record(RuleEvidence::Incomplete, RULE_RETURN_MISMATCH, "type.incomplete_view") if returns
          audit.record(RuleEvidence::Incomplete, RULE_ASSIGN_MISMATCH, "type.incomplete_view") if assigns
          audit.record(RuleEvidence::Incomplete, RULE_GENERIC_ARITY, "type.incomplete_view") if generics
        end
        return
      end
      ranges = collect_decl_macro_call_ranges
      check { |d, a| check_generic_arity(map, ranges, d, a) } if generics
      return unless returns || assigns
      bodies = resolve_bodies
      check_methods(include_file: assigns) do |node, diags, audit|
        if node
          next if ranges.any? { |range| range.covers?(node.range) }
          return_node = returns ? node.field(Syntax::Field::Type) : nil
          next unless return_node || assigns
        end
        body = node ? bodies.of_def(node) : bodies.file_body
        check_restrictions(body, return_node, ranges, diags, audit, assigns)
      end
    end

    private def check_generic_arity(map, ranges, diags, audit) : Nil
      @state.tree.root.walk do |node|
        Cooperative.checkpoint
        case node.kind
        when .macro_def?, .macro_expression?, .macro_statement?, .macro_begin?, .macro_for?, .macro_if?, .macro_unless?, .error?
          next false
        when .method_def?
          next false if Types::Infer.def_body_needs_expansion?(node)
        when .generic_instance_type?
          next false if node.has_error? || ranges.any? { |r| r.covers?(node.range) } || inside_body_macro_call?(node, map)
          name = node.named_children.first? || next false
          ns = map.namespace_at(@state.id, node.start_byte)
          id = map.lookup_path_raw(name.text, ns, file: @state.id) || next true
          info = map[id]
          next true unless info.kind.class? || info.kind.struct? || info.kind.module?
          next true if info.full_name.in?("Tuple", "NamedTuple", "Union", "Proc")
          args = node.field(Syntax::Field::Params).try(&.named_children.reject(&.kind.comment?)) || [] of Syntax::Node
          if map.declarations_incomplete?(id) || info.declaration_sites.empty? ||
             args.any? { |a| a.kind.splat_type? || a.kind.named_type? }
            audit.record(RuleEvidence::Incomplete, RULE_GENERIC_ARITY, "type.unknown_arity")
            next true
          end
          count = info.type_params.size
          minimum = info.splat_index ? count - 1 : count
          if args.size < minimum || (!info.splat_index && args.size != count)
            expected = info.splat_index ? "#{minimum}+" : minimum.to_s
            diags << Diagnostic.new(range: node.range, severity: DiagnosticSeverity::Error, code: RULE_GENERIC_ARITY,
              message: "wrong number of type vars for #{info.full_name} (given #{args.size}, expected #{expected})")
            audit.record(RuleEvidence::Rejected, RULE_GENERIC_ARITY)
          else
            audit.record(RuleEvidence::Accepted, RULE_GENERIC_ARITY)
          end
        end
        true
      end
    end

    private def check_restrictions(body : HIR::Body, return_node : Syntax::Node?, ranges, diags, audit, assigns) : Nil
      typing = resolve_typing
      map = typing.def_map
      table = typing.table
      result = infer_for_diagnostics(typing, body)
      ctx = result.ctx
      receiver = table[ctx.self_type]
      signature_self = receiver.kind.metaclass? ? receiver.args[0] : ctx.self_type
      unless result.complete?
        audit.record(RuleEvidence::Incomplete, RULE_RETURN_MISMATCH, "type.incomplete_body") if return_node
        audit.record(RuleEvidence::Incomplete, RULE_ASSIGN_MISMATCH, "type.incomplete_body") if assigns
        return
      end

      # An opaque declaration may add overloads or change field types.
      # A lexical restriction on an independent value remains checkable.
      uncertain = map.declarations_incomplete?(ctx.ns) && body.exprs.any? do |e|
        next true if e.kind.instance_var? || e.kind.class_var? || e.kind.self?
        next false unless e.kind.call?
        next result.resolutions[e.id]?.try(&.uncertainty.incomplete_declarations?) if e.receiver
        !known_program_value?(e, body, result, map, table)
      end
      if return_node && uncertain
        audit.record(RuleEvidence::Incomplete, RULE_RETURN_MISMATCH, "type.incomplete_body")
      elsif return_node && !body.expr(body.root).children.empty?
        expected = Types::TypeExprParser.parse(return_node.text, table, ctx.ns, ctx.scope(table), signature_self, file: @state.id)
        # Nil and Void methods discard the body value. Numeric assignment
        # conversions do not apply to the method's inferred return type.
        unless table.nil_type?(expected) || expected == table.void
          check_compatibility(result.return_type, expected, return_node.range, nil, RULE_RETURN_MISMATCH, diags, audit)
        end
      end
      return unless assigns
      body.exprs.each do |expr|
        next unless expr.kind.assign? || expr.kind.type_decl?
        Cooperative.checkpoint
        next if ranges.any? { |range| range.covers?(expr.range) }
        target = expr.kind.assign? ? body.expr(expr.children.first) : expr
        value_id = expr.children[expr.kind.assign? ? 1 : 0]? || next
        value = body.expr(value_id)
        ns = ctx.ns == Semantics::DefMap::PROGRAM ? map.namespace_at(@state.id, expr.range.start) : ctx.ns
        restriction = if bid = target.binding
                        binding = body.binding(bid)
                        binding.restriction if binding.kind.type_decl?
                      elsif (name = target.name) && name.starts_with?('@') && !name.starts_with?("@@")
                        map[ns].members[name]?.try(&.find { |s| s.item.kind.instance_var? && !s.item.initializer? && !s.item.origin.assigned_or_param? }).try(&.item.detail)
                      end
        next unless restriction
        if (uncertain && !independent_value?(value, body, result, map, table)) || (!target.binding && map.declarations_incomplete?(ns))
          audit.record(RuleEvidence::Incomplete, RULE_ASSIGN_MISMATCH, "type.incomplete_body")
          next
        end
        expected = Types::TypeExprParser.parse(restriction, table, ns, ctx.scope(table), signature_self, file: @state.id)
        check_compatibility(result.type_of(value_id), expected, value.range, value.kind.literal? ? value.syntax : nil, RULE_ASSIGN_MISMATCH, diags, audit)
      end
    end

    # Program may have a gap even when a single visible def matches.
    # A unique target alone does not prove coverage of union arguments.
    private def known_program_value?(expr, body, result, map, table) : Bool
      ctx = result.ctx
      return false unless ctx.ns == Semantics::DefMap::PROGRAM
      name = expr.name || return false
      resolution = result.resolutions[expr.id]? || return false
      return false unless resolution.kind.unique?
      candidate = resolution.candidates.first
      return false unless candidate.compat.compatible? && candidate.structural.compatible?
      return false if candidate.arg_types.any? { |id| table[id].kind.union? || incomplete_type?(id, table) }
      known_implicit_dispatch?(expr, name, ctx.ns, resolution, body, ctx.self_type, map, table)
    end

    # An unrelated unresolved call in the same file need not invalidate a
    # local initializer built entirely from literals and checked bare calls.
    private def independent_value?(expr, body, result, map, table, depth = 0) : Bool
      return true if expr.kind.literal?
      return false if depth > 6 || !expr.kind.call? || expr.receiver || expr.block
      return false unless known_program_value?(expr, body, result, map, table)
      expr.children.all? { |id| independent_value?(body.expr(id), body, result, map, table, depth + 1) } &&
        expr.named_args.all? { |_, id| independent_value?(body.expr(id), body, result, map, table, depth + 1) }
    end

    private def incomplete_type?(id : Types::TyId, table : Types::TypeTable, depth = 0) : Bool
      return true if depth > 6
      t = table[id]
      return true if t.kind.unknown? || t.kind.pending? || t.kind.type_param?
      if owner = t.def_id
        map = table.def_map
        return true if map.declarations_incomplete?(owner)
        info = map[owner]
        # Recursive aliases leave nominal references at the recursion
        # boundary. Bare generic and variadic names (including the Tuple
        # placeholders for unspecialized *args and **kwargs) omit their
        # parameters. Neither representation proves incompatibility.
        return true if info.kind.alias?
        if t.kind.named? && t.args.empty?
          return true if !info.type_params.empty? || info.full_name.in?("Tuple", "NamedTuple", "Proc", "Union")
        end
      end
      t.args.any? { |arg| incomplete_type?(arg, table, depth + 1) }
    end

    private def check_compatibility(actual, expected, range, literal, code, diags, audit) : Nil
      table = resolve_typing.table
      map = table.def_map
      return if actual == table.no_return || actual == expected
      if incomplete_type?(actual, table) || incomplete_type?(expected, table) ||
         abstract_argument?(actual, map, table) || abstract_argument?(expected, map, table)
        audit.record(RuleEvidence::Incomplete, code, "type.open_restriction")
        return
      end
      resolver = Types::CallResolver.new(table)
      fit = if code == RULE_ASSIGN_MISMATCH
              resolver.matches(actual, expected, literal)
            else
              resolver.matches_exactly(actual, expected)
            end
      if fit.incompatible?
        action = code == RULE_ASSIGN_MISMATCH ? "assignment" : "return value"
        diags << Diagnostic.new(range: range, severity: DiagnosticSeverity::Error, code: code,
          message: "expected #{action} to be #{table.to_s(expected)}, got #{table.to_s(actual)}")
        audit.record(RuleEvidence::Rejected, code)
      elsif fit.unknown?
        audit.record(RuleEvidence::Incomplete, code, "type.unknown_compatibility")
      else
        audit.record(RuleEvidence::Accepted, code)
      end
    end
  end
end
