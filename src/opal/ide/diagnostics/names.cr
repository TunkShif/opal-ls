module Opal::IDE
  class Diagnostics
    RULE_UNDEFINED_CONSTANT = "name.undefined_constant"
    RULE_PRIVATE_TYPE       = "name.private_type"

    private BUILTIN_PSEUDO_TYPES = Set{
      "Void", "NoReturn", "Self", "Object", "Reference", "Value", "Struct",
      "Number", "Int", "Int8", "UInt8", "Int16", "UInt16", "Int32", "UInt32",
      "Int64", "UInt64", "Int128", "UInt128", "Float", "Float32", "Float64",
      "Nil", "Bool", "Char", "Symbol", "Class", "Enum", "Pointer", "Tuple",
      "NamedTuple", "StaticArray", "Proc", "Union", "String", "Array", "Hash",
      "Range", "Slice", "Regex", "Exception", "Enumerable", "Indexable",
    }

    private def check_names(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      want_undef = @options.rule_enabled?(RULE_UNDEFINED_CONSTANT, tier: 4)
      want_priv = @options.rule_enabled?(RULE_PRIVATE_TYPE, tier: 4)
      return unless want_undef || want_priv

      map = @index.def_map_for(@state.id)
      if map.stats.any_capped?
        audit.record(RuleEvidence::Incomplete, RULE_UNDEFINED_CONSTANT, "name.map_capped")
        return
      end

      has_stdlib = !@index.project.stdlib_dir.nil?
      macro_call_ranges = collect_decl_macro_call_ranges
      no_text = ->(_f : FileId) { nil.as(String?) }

      @state.tree.root.walk do |node|
        Cooperative.checkpoint
        case node.kind
        when .require?, .macro_def?, .macro_begin?, .macro_for?, .macro_if?, .macro_unless?,
             .macro_expression?, .macro_statement?, .error?
          next false
        when .constant?
          # Skip constants inside declaration-level macro call arguments (`record Foo, ...`, `make Bar`).
          if macro_call_ranges.any? { |r| r.covers?(node.range) }
            next false
          end
          check_constant_node(node, map, no_text, has_stdlib, diags, audit, want_undef: want_undef, want_priv: want_priv)
          next false
        end
        true
      end
    end

    private def check_constant_node(
      node : Syntax::Node,
      map : Semantics::DefMap,
      no_text : Proc(FileId, String?),
      has_stdlib : Bool,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      *,
      want_undef : Bool,
      want_priv : Bool,
    ) : Nil
      return if node.has_error?
      return if constant_declaration_target?(node)

      text = node.text
      return if text.empty? || text == "_"

      parent = node.parent
      # Skip built-in compiler annotations (`@[Flags]`, `@[AlwaysInline]`, `@[Link(...)]`, ...).
      if parent && parent.kind.annotation_node?
        bare = text.lchop("::")
        return if IDE::Annotations::BY_NAME.has_key?(bare)
      end

      # Skip pseudo-types (`Void`, `NoReturn`, `Self`) and stdlib intrinsics when stdlib isn't loaded.
      bare_root = text.lchop("::")
      return if bare_root == "Void" || bare_root == "NoReturn" || bare_root == "Self"
      if !has_stdlib && !map.program.types.has_key?("Object") && BUILTIN_PSEUDO_TYPES.includes?(bare_root)
        audit.record(RuleEvidence::Incomplete, RULE_UNDEFINED_CONSTANT, "name.no_stdlib")
        return
      end

      # Skip type parameters and `forall` free variables in scope.
      if !text.includes?("::") && TypeParams.resolve(@state, node, text, map, no_text)
        audit.record(RuleEvidence::Accepted, RULE_UNDEFINED_CONSTANT)
        return
      end

      # Skip constants inside a macro call's arguments inside a def body (unevaluated AST path).
      if inside_body_macro_call?(node, map)
        audit.record(RuleEvidence::Incomplete, RULE_UNDEFINED_CONSTANT, "name.macro_call_arg")
        return
      end

      ns = map.namespace_at(@state.id, node.start_byte)
      if parent && (parent.kind.class_def? || parent.kind.struct_def? || parent.kind.module_def? || parent.kind.enum_def?)
        ns = map[ns].namespace || Semantics::DefMap::PROGRAM
      end

      # 1. Check compiler-injected constants (`ARGC_UNSAFE`, `Crystal::VERSION`, ...).
      if compiler_constant?(text, ns, map)
        audit.record(RuleEvidence::Accepted, RULE_UNDEFINED_CONSTANT)
        return
      end

      # 2. Try normal public resolution (types, aliases, constants).
      if constant_resolves?(text, ns, map, include_private: false)
        audit.record(RuleEvidence::Accepted, RULE_UNDEFINED_CONSTANT)
        return
      end

      # 3. Qualified reference to a `private` nested type or constant (`M::PrivateType` / `M::PRIVATE_CONST`)?
      # In Crystal, qualified `M::PrivateType` is forbidden even inside `M`.
      if text.includes?("::")
        if priv_hit = find_private_qualified_target(text, ns, map)
          if want_priv
            full_name, site = priv_hit
            related = site ? [DiagnosticRelated.new(site.file, site.item.name_range, "private declaration here")] : [] of DiagnosticRelated
            diags << Diagnostic.new(
              range: node.range,
              severity: DiagnosticSeverity::Error,
              code: RULE_PRIVATE_TYPE,
              message: "private constant #{full_name} referenced",
              related: related,
            )
            audit.record(RuleEvidence::Rejected, RULE_PRIVATE_TYPE)
          end
          return
        end
      end

      # 4. Otherwise unresolved — abstain if any relevant namespace/prefix is incomplete.
      return unless want_undef
      # Parameter restrictions participate in lazy overload matching.
      # A missing type there need not be resolved at any instantiation.
      if node.parent.try(&.kind.param?)
        audit.record(RuleEvidence::Incomplete, RULE_UNDEFINED_CONSTANT, "name.lazy_restriction")
        return
      end
      if @index.isolated_project_file?(@state.id)
        audit.record(RuleEvidence::Incomplete, RULE_UNDEFINED_CONSTANT, "name.isolated_file_view")
        return
      end
      if map[ns].kind.module? && !text.includes?("::")
        map.descendants(ns).each do |host|
          if constant_resolves?(text, host, map, include_private: true) ||
             map.ancestors(host).any? { |ancestor| map[ancestor].type_params.includes?(text) }
            audit.record(RuleEvidence::Accepted, RULE_UNDEFINED_CONSTANT)
            return
          end
        end
      end
      if namespace_chain_incomplete?(text, ns, map)
        audit.record(RuleEvidence::Incomplete, RULE_UNDEFINED_CONSTANT, "name.incomplete_namespace")
        return
      end
      # Abstain when inside a `lib` body and stdlib is absent or lib is incomplete.
      if map[ns].kind.lib? && (!has_stdlib || map.declarations_incomplete?(ns))
        audit.record(RuleEvidence::Incomplete, RULE_UNDEFINED_CONSTANT, "name.incomplete_lib")
        return
      end
      # Abstain on `type_param` in `superclass` / generic args when enclosing type is reopened without params in this file.
      if !text.includes?("::") && enclosing_type_has_param?(ns, text, map)
        audit.record(RuleEvidence::Accepted, RULE_UNDEFINED_CONSTANT)
        return
      end

      diags << Diagnostic.new(
        range: node.range,
        severity: DiagnosticSeverity::Error,
        code: RULE_UNDEFINED_CONSTANT,
        message: "undefined constant #{text}",
      )
      audit.record(RuleEvidence::Rejected, RULE_UNDEFINED_CONSTANT)
    end

    # True when `node` is the declared name of a type, constant, enum member, or
    # type parameter rather than a reference to an existing constant.
    private def constant_declaration_target?(node : Syntax::Node) : Bool
      parent = node.parent || return false
      case parent.kind
      when .class_def?, .struct_def?, .module_def?, .enum_def?, .lib_def?,
           .annotation_def?, .c_struct_def?, .union_def?, .alias_node?, .type_def?
        parent.field(Syntax::Field::Name) == node
      when .const_assign?
        parent.field(Syntax::Field::Lhs) == node
      when .param_list?, .forall?, .splat_type?
        # Type parameter declarations (`class Foo(T)`, `class Foo(*T)`, `def f forall T`).
        if parent.kind.forall?
          true
        elsif parent.kind.param_list?
          gp = parent.parent
          !!(gp && (gp.kind.class_def? || gp.kind.struct_def? || gp.kind.module_def?))
        else
          # `splat_type` inside `class Foo(*T)`
          gp = parent.parent
          ggp = gp.try(&.parent)
          !!(gp && gp.kind.param_list? && ggp && (ggp.kind.class_def? || ggp.kind.struct_def? || ggp.kind.module_def?))
        end
      when .expressions?
        # Bare constant directly inside an `enum` body is an enum member declaration.
        parent.parent.try(&.kind.enum_def?) == true
      else
        false
      end
    end

    private def inside_body_macro_call?(node : Syntax::Node, map : Semantics::DefMap) : Bool
      cur = node.parent
      while cur
        if cur.kind.call?
          if m = cur.field(Syntax::Field::Method)
            mname = m.text
            # Built-in macro-like forms (`describe`, `it`, `record`, etc.) or any known macro in DefMap.
            return true if mname == "typeof" || mname == "sizeof" || mname == "offsetof" ||
                           mname == "alignof" || mname == "instance_sizeof" || mname == "instance_alignof" ||
                           mname == "pointerof"
            ns = map.namespace_at(@state.id, cur.start_byte)
            return true if macro_named_in_scope?(mname, ns, map)
          end
        end
        break if cur.kind.method_def? || cur.kind.class_def? || cur.kind.module_def? || cur.kind.struct_def?
        cur = cur.parent
      end
      false
    end

    private def macro_named_in_scope?(name : String, ns : Semantics::TypeId, map : Semantics::DefMap) : Bool
      cur = ns.as(Semantics::TypeId?)
      while c = cur
        map.ancestors(c).each do |anc|
          if sites = map[anc].members[name]?
            return true if sites.any?(&.item.kind.macro?)
          end
        end
        cur = map[c].namespace
      end
      if obj = map.program.types["Object"]?
        return true if map.lookup_member(obj, name).any?(&.item.kind.macro?)
      end
      false
    end

    private def compiler_constant?(text : String, ns : Semantics::TypeId, map : Semantics::DefMap) : Bool
      owner_path, sep, name = text.rpartition("::")
      if sep.empty?
        return true if Types::CompilerConstants.find("", name)
        return true if map[ns].full_name == "Crystal" && Types::CompilerConstants.find("Crystal", name)
      elsif owner_path.empty?
        return true if Types::CompilerConstants.find("", name)
      elsif owner_path.lchop("::") == "Crystal"
        return true if Types::CompilerConstants.find("Crystal", name)
      end
      false
    end

    private def constant_resolves?(
      text : String,
      ns : Semantics::TypeId,
      map : Semantics::DefMap,
      *,
      include_private : Bool,
    ) : Bool
      # 1. Type / module / alias / enum / lib / annotation lookup.
      if map.lookup_path_raw(text, ns, file: @state.id, include_private: include_private)
        return true
      end

      # 2. Constant member lookup (`Foo::BAR` or unqualified `BAR`).
      owner_path, sep, name = text.rpartition("::")
      if sep.empty?
        cur = ns.as(Semantics::TypeId?)
        while c = cur
          const_file = c == Semantics::DefMap::PROGRAM ? @state.id : nil
          return true if map.lookup_constant_site(c, name, file: const_file, include_private: true)
          cur = map[c].namespace
        end
        return false
      end

      owner = if owner_path.empty?
                Semantics::DefMap::PROGRAM
              else
                map.lookup_path(owner_path, ns, file: @state.id, include_private: include_private)
              end
      return false unless owner
      const_file = owner == Semantics::DefMap::PROGRAM ? @state.id : nil
      !map.lookup_constant_site(owner, name, file: const_file, include_private: include_private).nil?
    end

    # Returns `{full_name, site?}` when qualified `text` (`M::PrivateType` or `M::PRIVATE_CONST`)
    # resolves ONLY when `include_private: true`, confirming a private constant/type violation.
    private def find_private_qualified_target(
      text : String,
      ns : Semantics::TypeId,
      map : Semantics::DefMap,
    ) : {String, Semantics::Site?}?
      # Check if it resolves to a private type/alias via `include_private: true`.
      if tid = map.lookup_path_raw(text, ns, file: @state.id, include_private: true)
        info = map[tid]
        # Must actually be a private nested type (or transitively through a private segment).
        if info.private_type? || path_has_private_segment?(text, ns, map)
          return {info.full_name, info.declaration_sites.first?}
        end
      end

      # Check qualified constant member (`M::PRIVATE_CONST`).
      owner_path, sep, name = text.rpartition("::")
      return nil if sep.empty?
      owner = owner_path.empty? ? Semantics::DefMap::PROGRAM : map.lookup_path(owner_path, ns, file: @state.id, include_private: true)
      return nil unless owner
      if found = map.lookup_constant_site(owner, name, file: nil, include_private: true)
        declarer, site = found
        if site.item.visibility.private? && !(declarer == Semantics::DefMap::PROGRAM && site.file == @state.id)
          full = map[declarer].full_name
          return {full.empty? ? name : "#{full}::#{name}", site}
        end
      end
      nil
    end

    private def path_has_private_segment?(text : String, ns : Semantics::TypeId, map : Semantics::DefMap) : Bool
      parts = text.lchop("::").split("::")
      return false if parts.size < 2
      prefix = text.starts_with?("::") ? "::" : ""
      parts.each_with_index do |seg, i|
        prefix = i == 0 ? "#{prefix}#{seg}" : "#{prefix}::#{seg}"
        if tid = map.lookup_path_raw(prefix, ns, file: @state.id, include_private: true)
          return true if map[tid].private_type?
        end
      end
      false
    end

    private def namespace_chain_incomplete?(text : String, ns : Semantics::TypeId, map : Semantics::DefMap) : Bool
      return true if map.stats.any_capped?
      # Check if any non-PROGRAM enclosing namespace is incomplete.
      cur = ns.as(Semantics::TypeId?)
      while c = cur
        if c != Semantics::DefMap::PROGRAM && map.declarations_incomplete?(c)
          return true
        end
        cur = map[c].namespace
      end

      # For qualified paths (`A::B::C`), check if any resolved prefix namespace is incomplete
      # or is an alias/generic whose target couldn't be resolved.
      if text.includes?("::")
        owner_path, _, _ = text.rpartition("::")
        unless owner_path.empty?
          if owner = map.lookup_path(owner_path, ns, file: @state.id, include_private: true)
            return true if owner != Semantics::DefMap::PROGRAM && map.declarations_incomplete?(owner)
            return true if map[owner].kind.alias? # unresolved alias target
          else
            # Prefix itself is missing; check whether the first segment resolves to an incomplete type.
            first = owner_path.lchop("::").split("::").first
            if first_id = map.lookup_path(first, ns, file: @state.id, include_private: true)
              return true if first_id != Semantics::DefMap::PROGRAM && map.declarations_incomplete?(first_id)
            end
          end
        end
      end
      false
    end

    private def enclosing_type_has_param?(ns : Semantics::TypeId, name : String, map : Semantics::DefMap) : Bool
      return false if ns == Semantics::DefMap::PROGRAM
      map[ns].type_params.includes?(name)
    end
  end
end
