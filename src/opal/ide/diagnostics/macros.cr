module Opal::IDE
  class Diagnostics
    RULE_MACRO_RAISE             = "macro.raise"
    RULE_MACRO_ARITY             = "macro.arity"
    RULE_MACRO_UNKNOWN_NAMED_ARG = "macro.unknown_named_arg"
    RULE_MACRO_MISSING_ARG       = "macro.missing_arg"

    private MACRO_PSEUDO_NAMES = Set{
      "require", "include", "extend", "sizeof", "alignof", "instance_sizeof",
      "instance_alignof", "offsetof", "typeof", "pointerof", "previous_def",
      "super", "yield", "raise", "puts", "print", "p", "pp", "spawn", "sleep",
      "record", "getter", "getter?", "getter!", "setter", "property", "property?",
      "property!", "class_getter", "class_getter?", "class_getter!", "class_setter",
      "class_property", "class_property?", "class_property!", "forward_missing_to",
    }

    private def check_macros(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      want_raise = @options.rule_enabled?(RULE_MACRO_RAISE, tier: 3)
      want_arity = @options.rule_enabled?(RULE_MACRO_ARITY, tier: 3)
      want_unknown_named = @options.rule_enabled?(RULE_MACRO_UNKNOWN_NAMED_ARG, tier: 3)
      want_missing = @options.rule_enabled?(RULE_MACRO_MISSING_ARG, tier: 3)
      return unless want_raise || want_arity || want_unknown_named || want_missing

      map = @index.def_map_for(@state.id)
      if want_raise
        check_macro_raises(map, diags, audit)
      end

      if want_arity || want_unknown_named || want_missing
        Cooperative.checkpoint
        check_macro_call_bindings(map, diags, audit, want_arity: want_arity, want_unknown_named: want_unknown_named, want_missing: want_missing)
      end
    end

    # -- Confirmed `{% raise "..." %}` / `node.raise("...")` ------------------

    private def check_macro_raises(
      map : Semantics::DefMap,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      recorded = map.macro_diagnostics_for(@state.id)
      if recorded.empty?
        audit.record(RuleEvidence::Accepted, RULE_MACRO_RAISE)
        return
      end

      bytesize = @state.text.bytesize.to_u32
      recorded.each do |md|
        next unless md.kind.raise?
        start = Math.min(md.range.start, bytesize)
        stop = Math.min(md.range.end, bytesize)
        range = TextRange.new(start, Math.max(start, stop))
        related = [] of DiagnosticRelated
        if (mf = md.macro_file) && (mr = md.macro_range)
          unless mf == @state.id && mr == range
            label = md.macro_name ? "in macro '#{md.macro_name}'" : "in macro expansion"
            related << DiagnosticRelated.new(mf, mr, label)
          end
        end
        diags << Diagnostic.new(
          range: range,
          severity: DiagnosticSeverity::Error,
          code: RULE_MACRO_RAISE,
          message: md.message,
          related: related,
        )
        audit.record(RuleEvidence::Rejected, RULE_MACRO_RAISE)
      end
    end

    # -- Deterministic declaration macro arg-binding errors -------------------

    private def check_macro_call_bindings(
      map : Semantics::DefMap,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      *,
      want_arity : Bool,
      want_unknown_named : Bool,
      want_missing : Bool,
    ) : Nil
      items = @index.entry?(@state.id).try(&.items) || Items::Lower.lower(@state.tree)
      flags = @index.project.flags
      walk_macro_calls_in_scope(
        items.macro_calls,
        items.items,
        Semantics::DefMap::PROGRAM,
        map,
        flags,
        diags,
        audit,
        want_arity: want_arity,
        want_unknown_named: want_unknown_named,
        want_missing: want_missing,
      )
    end

    private def walk_macro_calls_in_scope(
      calls : Array(Items::MacroCall),
      child_items : Array(Items::Item),
      ns : Semantics::TypeId,
      map : Semantics::DefMap,
      flags : Set(String),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      *,
      want_arity : Bool,
      want_unknown_named : Bool,
      want_missing : Bool,
    ) : Nil
      calls.each do |call|
        Cooperative.checkpoint
        check_single_macro_call_binding(
          call, ns, map, flags, diags, audit,
          want_arity: want_arity,
          want_unknown_named: want_unknown_named,
          want_missing: want_missing,
        )
      end

      child_items.each do |item|
        next unless item.kind.namespace? && item.origin.source?
        next unless Items::Cond.all(item.conditions, flags) == true
        next if item.kind.lib? || item.kind.enum?
        child_ns = map.namespace_at(@state.id, item.name_range.start)
        walk_macro_calls_in_scope(
          item.macro_calls,
          item.children,
          child_ns,
          map,
          flags,
          diags,
          audit,
          want_arity: want_arity,
          want_unknown_named: want_unknown_named,
          want_missing: want_missing,
        )
      end
    end

    private def check_single_macro_call_binding(
      call : Items::MacroCall,
      ns : Semantics::TypeId,
      map : Semantics::DefMap,
      flags : Set(String),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      *,
      want_arity : Bool,
      want_unknown_named : Bool,
      want_missing : Bool,
    ) : Nil
      return if call.builtin || MACRO_PSEUDO_NAMES.includes?(call.name)

      cond = Items::Cond.all(call.conditions, flags)
      return if cond == false
      if cond.nil?
        audit.record(RuleEvidence::Incomplete, RULE_MACRO_ARITY, "macro_call.unknown_cond")
        return
      end

      if call.has_splat || call.has_double_splat
        audit.record(RuleEvidence::Incomplete, RULE_MACRO_ARITY, "macro_call.has_splat")
        return
      end

      node = @state.tree.node_at(call.range.start, call.range.end, named: true)
      if node && node.has_error?
        audit.record(RuleEvidence::Incomplete, RULE_MACRO_ARITY, "macro_call.syntax_error")
        return
      end

      # Gather all visible macro candidates and verify no def/method_missing/incomplete scope exists.
      candidates, status = collect_macro_candidates(map, call, ns)
      case status
      when :incomplete
        audit.record(RuleEvidence::Incomplete, RULE_MACRO_ARITY, "macro_call.incomplete_scope")
        return
      when :has_def, :no_macros
        return
      end

      # If any visible macro overload matches, the call is valid.
      if candidates.any? { |s| macro_call_matches?(s.item, call) }
        audit.record(RuleEvidence::Accepted, RULE_MACRO_ARITY)
        return
      end

      # Every visible macro overload failed binding (and no def / method_missing exists).
      if candidates.size == 1
        site = candidates.first
        code, msg = diagnose_macro_binding_failure(site.item, call)
        return unless code && msg
        return if code == RULE_MACRO_ARITY && !want_arity
        return if code == RULE_MACRO_UNKNOWN_NAMED_ARG && !want_unknown_named
        return if code == RULE_MACRO_MISSING_ARG && !want_missing
        diags << Diagnostic.new(
          range: call.name_range,
          severity: DiagnosticSeverity::Error,
          code: code,
          message: msg,
          related: [DiagnosticRelated.new(site.file, site.item.name_range, "macro '#{call.name}' defined here")],
        )
        audit.record(RuleEvidence::Rejected, code)
      elsif want_arity
        related = candidates.first(4).map { |s| DiagnosticRelated.new(s.file, s.item.name_range, "macro '#{call.name}' defined here") }
        diags << Diagnostic.new(
          range: call.name_range,
          severity: DiagnosticSeverity::Error,
          code: RULE_MACRO_ARITY,
          message: "no overload matches macro '#{call.name}' with #{call.pos_count} positional argument#{call.pos_count == 1 ? "" : "s"}",
          related: related,
        )
        audit.record(RuleEvidence::Rejected, RULE_MACRO_ARITY)
      end
    end

    private def collect_macro_candidates(
      map : Semantics::DefMap,
      call : Items::MacroCall,
      ns : Semantics::TypeId,
    ) : {Array(Semantics::Site), Symbol}
      return {[] of Semantics::Site, :incomplete} if map.stats.capped?

      macros = [] of Semantics::Site
      seen_scopes = Set(Semantics::TypeId).new

      if recv = call.receiver
        target = Semantics::DeclHost.resolve_type(map, recv, ns, file: @state.id)
        return {[] of Semantics::Site, :no_macros} unless target
        return {[] of Semantics::Site, :has_def} if class_method_or_missing_exists?(map, target, call.name)
        ancs = macro_ancestors(map, target)
        ancs.each do |anc|
          return {[] of Semantics::Site, :incomplete} if anc != Semantics::DefMap::PROGRAM && map.declarations_incomplete?(anc)
          if sites = map[anc].members[call.name]?
            sites.each do |s|
              next unless s.item.kind.macro?
              next if s.item.visibility.private?
              macros << s
            end
          end
        end
        return {macros, macros.empty? ? :no_macros : :ok}
      end

      # Receiverless call in `ns`: check whether a class/top-level `def` or `method_missing` exists.
      return {[] of Semantics::Site, :has_def} if ns != Semantics::DefMap::PROGRAM && class_method_or_missing_exists?(map, ns, call.name)
      return {[] of Semantics::Site, :has_def} if top_level_def_or_missing_exists?(map, call.name)

      cur = ns.as(Semantics::TypeId?)
      while c = cur
        if seen_scopes.add?(c)
          macro_ancestors(map, c).each do |anc|
            return {[] of Semantics::Site, :incomplete} if anc != Semantics::DefMap::PROGRAM && map.declarations_incomplete?(anc)
            if sites = map[anc].members[call.name]?
              sites.each do |s|
                next unless s.item.kind.macro?
                next if anc == Semantics::DefMap::PROGRAM && s.item.visibility.private? && s.file != @state.id
                macros << s
              end
            end
          end
        end
        cur = map[c].namespace
      end

      # Deduplicate overridden macros sharing the exact same site.
      macros.uniq! { |s| {s.file, s.item.range} }
      {macros, macros.empty? ? :no_macros : :ok}
    end

    private def macro_ancestors(map : Semantics::DefMap, id : Semantics::TypeId) : Array(Semantics::TypeId)
      ancs = map.ancestors(id)
      kind = map[id].kind
      if (kind.module? || kind.program?) && (obj = map.program.types["Object"]?) && !ancs.includes?(obj)
        ancs = ancs + [obj]
      end
      ancs
    end

    private def class_method_or_missing_exists?(map : Semantics::DefMap, target : Semantics::TypeId, name : String) : Bool
      return true unless map.lookup_class_member(target, name).empty?
      return true unless map.lookup_class_member(target, "method_missing").empty?
      if cls = map.program.types["Class"]?
        return true if map.lookup_member(cls, name).any?(&.item.kind.def?)
        return true if map.lookup_member(cls, "method_missing").any?(&.item.kind.macro?)
      end
      if obj = map.program.types["Object"]?
        return true if map.lookup_member(obj, name).any?(&.item.kind.def?)
      end
      false
    end

    private def top_level_def_or_missing_exists?(map : Semantics::DefMap, name : String) : Bool
      if sites = map[Semantics::DefMap::PROGRAM].members[name]?
        return true if sites.any? { |s| s.item.kind.def? && (!s.item.visibility.private? || s.file == @state.id) }
      end
      if obj = map.program.types["Object"]?
        return true if map.lookup_member(obj, name).any?(&.item.kind.def?)
      end
      false
    end

    private def macro_call_matches?(macro_item : Items::Item, call : Items::MacroCall) : Bool
      diagnose_macro_binding_failure(macro_item, call)[0].nil?
    end

    private def diagnose_macro_binding_failure(macro_item : Items::Item, call : Items::MacroCall) : {String?, String?}
      sig = macro_item.signature || return {nil, nil}
      if splat = sig.params.find { |p| p.kind.splat? && call.named_keys.any? { |key| key == p.name || key == p.call_name } }
        key = call.named_keys.find { |k| k == splat.name || k == splat.call_name } || splat.name || ""
        return {RULE_MACRO_ARITY, "named argument '#{key}' targets a splat parameter of macro '#{call.name}'"}
      end

      pre_splat = [] of Items::Param
      post_splat = [] of Items::Param
      saw_splat = false
      splat_named = false
      has_double_splat = false

      sig.params.each do |p|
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

      if !splat_named && call.pos_count > pre_splat.size
        min_req = pre_splat.count(&.default.nil?)
        expected = min_req == pre_splat.size ? "#{pre_splat.size}" : "#{min_req}..#{pre_splat.size}"
        return {RULE_MACRO_ARITY, "wrong number of arguments for macro '#{call.name}' (given #{call.pos_count}, expected #{expected})"}
      end

      bound_pos = Math.min(call.pos_count, pre_splat.size)
      remaining = call.named_keys.dup

      bound_pos.times do |i|
        if (cname = pre_splat[i].call_name) && remaining.includes?(cname)
          return {RULE_MACRO_ARITY, "argument for parameter '#{cname}' already specified"}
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
          return {RULE_MACRO_ARITY, "wrong number of arguments for macro '#{call.name}' (given #{call.pos_count}, expected #{expected})"}
        end
      end

      post_splat.each do |p|
        cname = p.call_name
        if cname && (idx = remaining.index(cname))
          remaining.delete_at(idx)
        elsif p.default.nil?
          return {RULE_MACRO_MISSING_ARG, "missing argument: #{cname || p.name}"}
        end
      end

      if !remaining.empty? && !has_double_splat
        return {RULE_MACRO_UNKNOWN_NAMED_ARG, "no parameter named '#{remaining.first}'"}
      end

      {nil, nil}
    end
  end
end
