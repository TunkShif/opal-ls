module Opal::IDE
  class Diagnostics
    RULE_REOPEN_KIND_MISMATCH  = "decl.reopen_kind_mismatch"
    RULE_DUPLICATE_ENUM_MEMBER = "decl.duplicate_enum_member"
    RULE_DUPLICATE_PARAM       = "decl.duplicate_param"
    RULE_INVALID_VISIBILITY    = "decl.invalid_visibility"

    private def check_declarations(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      want_reopen = @options.rule_enabled?(RULE_REOPEN_KIND_MISMATCH, tier: 2)
      want_enum = @options.rule_enabled?(RULE_DUPLICATE_ENUM_MEMBER, tier: 2)
      want_param = @options.rule_enabled?(RULE_DUPLICATE_PARAM, tier: 2)
      want_vis = @options.rule_enabled?(RULE_INVALID_VISIBILITY, tier: 2)
      return unless want_reopen || want_enum || want_param || want_vis

      if want_reopen || want_enum
        map = diagnostic_map
        check_reopen_kind_mismatch(map, diags, audit) if want_reopen
        Cooperative.checkpoint
        check_duplicate_enum_members(map, diags, audit) if want_enum
      end

      Cooperative.checkpoint
      check_duplicate_params(diags, audit) if want_param
      Cooperative.checkpoint
      check_invalid_visibility(diags, audit) if want_vis
    end

    # -- Reopening kind mismatch (`decl.reopen_kind_mismatch`) ----------------

    private def check_reopen_kind_mismatch(
      map : Semantics::DefMap,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      flags = @index.project.flags
      map.declared_types_in(@state.id).each do |type_id|
        Cooperative.checkpoint
        info = map[type_id]
        check_type_reopen_kinds(map, info, flags, diags, audit)
        check_type_vs_constant_conflict(map, info, flags, diags, audit)
      end
    end

    private def check_type_reopen_kinds(
      map : Semantics::DefMap,
      info : Semantics::TypeInfo,
      flags : Set(String),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      # Keep only explicit source declarations whose active condition is proven true.
      active_sites = [] of Semantics::Site
      has_unknown_cond = false
      info.sites.each do |site|
        next unless site.item.origin.source?
        next unless site.item.kind.type?
        cond = Items::Cond.all(site.item.conditions, flags)
        if cond.nil?
          has_unknown_cond = true
          next
        end
        next unless cond
        active_sites << site
      end

      if has_unknown_cond && active_sites.size <= 1
        audit.record(RuleEvidence::Incomplete, RULE_REOPEN_KIND_MISMATCH, "reopen.unknown_cond")
        return
      end

      # Compare against pre-prelude intrinsic kind (e.g. `class Int32` vs intrinsic `struct Int32`).
      if info.intrinsic?
        active_sites.each do |site|
          next unless site.file == @state.id
          site_kind = Semantics::TypeKind.from(site.item.kind)
          next if site_kind == info.kind
          next if site_kind.alias? && alias_compatible_kind?(map, info, info.kind)
          diags << Diagnostic.new(
            range: site.item.name_range,
            severity: DiagnosticSeverity::Error,
            code: RULE_REOPEN_KIND_MISMATCH,
            message: "#{info.name} is not a #{type_kind_desc(site_kind)}, it's a #{type_kind_desc(info.kind)}",
          )
          audit.record(RuleEvidence::Rejected, RULE_REOPEN_KIND_MISMATCH)
        end
        return
      end

      return if active_sites.size < 2

      first_site = active_sites.first
      first_kind = Semantics::TypeKind.from(first_site.item.kind)

      mismatched = false
      active_sites.each_with_index do |site, idx|
        site_kind = Semantics::TypeKind.from(site.item.kind)
        if site_kind == first_kind
          # Crystal forbids reopening an `alias`, `c_struct`, `c_union`, or `type_def`
          # with the same name; abstain if any site has an unknown condition.
          if idx > 0 && site.file == @state.id && !has_unknown_cond &&
             (site_kind.alias? || site_kind.c_struct? || site_kind.c_union? || site_kind.type_def?)
            msg = site_kind.alias? ? "alias #{info.name} is already defined" : "#{info.name} is already defined"
            diags << Diagnostic.new(
              range: site.item.name_range,
              severity: DiagnosticSeverity::Error,
              code: RULE_REOPEN_KIND_MISMATCH,
              message: msg,
              related: [DiagnosticRelated.new(first_site.file, first_site.item.name_range, "previous declaration here")],
            )
            audit.record(RuleEvidence::Rejected, RULE_REOPEN_KIND_MISMATCH)
            mismatched = true
          end
          next
        end

        # Crystal allows reopening an alias as the aliased type's kind (`alias A = B; class A`).
        if first_kind.alias?
          resolved_kind = resolved_alias_kind(map, info)
          if resolved_kind.nil?
            audit.record(RuleEvidence::Incomplete, RULE_REOPEN_KIND_MISMATCH, "reopen.unresolved_alias")
            next
          end
          next if resolved_kind == site_kind
          if site.file == @state.id
            diags << Diagnostic.new(
              range: site.item.name_range,
              severity: DiagnosticSeverity::Error,
              code: RULE_REOPEN_KIND_MISMATCH,
              message: "#{info.name} is not a #{type_kind_desc(site_kind)}, it's a #{type_kind_desc(resolved_kind)}",
              related: [DiagnosticRelated.new(first_site.file, first_site.item.name_range, "aliased here")],
            )
            audit.record(RuleEvidence::Rejected, RULE_REOPEN_KIND_MISMATCH)
            mismatched = true
          end
          next
        end

        if site_kind.alias?
          if site.file == @state.id
            diags << Diagnostic.new(
              range: site.item.name_range,
              severity: DiagnosticSeverity::Error,
              code: RULE_REOPEN_KIND_MISMATCH,
              message: "can't alias #{info.name} because it's already defined as a #{type_kind_desc(first_kind)}",
              related: [DiagnosticRelated.new(first_site.file, first_site.item.name_range, "previous declaration as #{type_kind_desc(first_kind)}")],
            )
            audit.record(RuleEvidence::Rejected, RULE_REOPEN_KIND_MISMATCH)
            mismatched = true
          end
          next
        end

        if site.file == @state.id
          diags << Diagnostic.new(
            range: site.item.name_range,
            severity: DiagnosticSeverity::Error,
            code: RULE_REOPEN_KIND_MISMATCH,
            message: "#{info.name} is not a #{type_kind_desc(site_kind)}, it's a #{type_kind_desc(first_kind)}",
            related: [DiagnosticRelated.new(first_site.file, first_site.item.name_range, "previous declaration as #{type_kind_desc(first_kind)}")],
          )
          audit.record(RuleEvidence::Rejected, RULE_REOPEN_KIND_MISMATCH)
          mismatched = true
        end
      end

      audit.record(RuleEvidence::Accepted, RULE_REOPEN_KIND_MISMATCH) unless mismatched
    end

    private def check_type_vs_constant_conflict(
      map : Semantics::DefMap,
      info : Semantics::TypeInfo,
      flags : Set(String),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      ns_id = info.namespace || return
      return if info.private_file # file-private top-level type does not collide with global constants
      ns_info = map[ns_id]
      const_sites = ns_info.members[info.name]?.try do |sites|
        sites.select { |s| s.item.kind.constant? && s.item.origin.source? && Items::Cond.all(s.item.conditions, flags) == true }
      end
      return unless const_sites && !const_sites.empty?
      if info.sites.any? { |s| s.item.origin.source? && Items::Cond.all(s.item.conditions, flags).nil? }
        audit.record(RuleEvidence::Incomplete, RULE_REOPEN_KIND_MISMATCH, "reopen.unknown_cond")
        return
      end

      first_const = const_sites.first
      info.sites.each do |site|
        next unless site.file == @state.id && site.item.origin.source? && site.item.kind.type?
        next unless Items::Cond.all(site.item.conditions, flags) == true
        site_kind = Semantics::TypeKind.from(site.item.kind)
        diags << Diagnostic.new(
          range: site.item.name_range,
          severity: DiagnosticSeverity::Error,
          code: RULE_REOPEN_KIND_MISMATCH,
          message: "#{info.name} is not a #{type_kind_desc(site_kind)}, it's a constant",
          related: [DiagnosticRelated.new(first_const.file, first_const.item.name_range, "constant declared here")],
        )
        audit.record(RuleEvidence::Rejected, RULE_REOPEN_KIND_MISMATCH)
      end
    end

    private def resolved_alias_kind(map : Semantics::DefMap, info : Semantics::TypeInfo) : Semantics::TypeKind?
      target_id = map.resolve_alias(info.id)
      return nil if target_id == info.id
      map[target_id].kind
    end

    private def alias_compatible_kind?(map : Semantics::DefMap, info : Semantics::TypeInfo, expected : Semantics::TypeKind) : Bool
      resolved_alias_kind(map, info) == expected
    end

    private def type_kind_desc(kind : Semantics::TypeKind) : String
      case kind
      in .program?    then "program"
      in .module?     then "module"
      in .class?      then "class"
      in .struct?     then "struct"
      in .enum?       then "enum"
      in .lib?        then "lib"
      in .annotation? then "annotation"
      in .c_struct?   then "C struct"
      in .c_union?    then "C union"
      in .alias?      then "alias"
      in .type_def?   then "type"
      end
    end

    # -- Duplicate enum members (`decl.duplicate_enum_member`) ----------------

    private def check_duplicate_enum_members(
      map : Semantics::DefMap,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      flags = @index.project.flags
      seen_enums = Set(Semantics::TypeId).new
      map.types_in(@state.id).each do |type_id|
        next unless seen_enums.add?(type_id)
        Cooperative.checkpoint
        info = map[type_id]
        next unless info.kind.enum?

        enum_sites = info.sites.select do |s|
          s.item.kind.enum? && s.item.origin.source? && Items::Cond.all(s.item.conditions, flags) == true
        end
        next if enum_sites.empty?

        in_lib = (ns = info.namespace) ? map[ns].kind.lib? : false
        first_member_site : Semantics::Site? = nil

        enum_sites.each do |es|
          members = es.item.children.select { |c| c.kind.constant? && c.origin.source? }
          active_members = [] of Items::Item
          has_unknown = false
          members.each do |m|
            cond = Items::Cond.all(m.conditions, flags)
            if cond.nil?
              has_unknown = true
            elsif cond
              active_members << m
            end
          end

          # Reopening an enum and adding more constants is forbidden by Crystal.
          if !active_members.empty?
            if prev = first_member_site
              if es.file == @state.id && !has_unknown
                diags << Diagnostic.new(
                  range: active_members.first.name_range,
                  severity: DiagnosticSeverity::Error,
                  code: RULE_DUPLICATE_ENUM_MEMBER,
                  message: "can't reopen enum '#{info.name}' and add more constants to it",
                  related: [DiagnosticRelated.new(prev.file, prev.item.name_range, "enum '#{info.name}' declared here")],
                )
                audit.record(RuleEvidence::Rejected, RULE_DUPLICATE_ENUM_MEMBER)
              end
            else
              first_member_site = es
            end
          end

          next unless es.file == @state.id

          seen_names = {} of String => Items::Item
          had_error = false
          active_members.each do |m|
            if prev_m = seen_names[m.name]?
              diags << Diagnostic.new(
                range: m.name_range,
                severity: DiagnosticSeverity::Error,
                code: RULE_DUPLICATE_ENUM_MEMBER,
                message: "enum '#{info.name}' already contains a member named '#{m.name}'",
                related: [DiagnosticRelated.new(@state.id, prev_m.name_range, "first declared here")],
              )
              audit.record(RuleEvidence::Rejected, RULE_DUPLICATE_ENUM_MEMBER)
              had_error = true
            else
              seen_names[m.name] = m
            end

            # Crystal auto-generates `All` for non-lib `@[Flags]` enums and forbids redefining it.
            if info.flags_enum? && !in_lib && m.name == "All"
              diags << Diagnostic.new(
                range: m.name_range,
                severity: DiagnosticSeverity::Error,
                code: RULE_DUPLICATE_ENUM_MEMBER,
                message: "flags enum can't redefine All member. None and All are autogenerated",
              )
              audit.record(RuleEvidence::Rejected, RULE_DUPLICATE_ENUM_MEMBER)
              had_error = true
            end
          end

          if has_unknown
            audit.record(RuleEvidence::Incomplete, RULE_DUPLICATE_ENUM_MEMBER, "enum.unknown_cond")
          elsif !had_error
            audit.record(RuleEvidence::Accepted, RULE_DUPLICATE_ENUM_MEMBER)
          end
        end
      end
    end

    # -- Duplicate parameter names (`decl.duplicate_param`) -------------------

    private def check_duplicate_params(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      tree = @state.tree
      tree.root.walk do |node|
        Cooperative.checkpoint
        case node.kind
        when .method_def?, .abstract_method_def?, .macro_def?
          if pl = node.field(Syntax::Field::Params)
            check_def_param_list(pl, diags, audit)
          end
          # Do not descend into macro_def bodies (template syntax may contain macro loops).
          next false if node.kind.macro_def?
        when .fun_def?
          if pl = node.field(Syntax::Field::Params)
            check_simple_param_list(pl, "fun", allow_underscore: false, diags: diags, audit: audit)
          end
        when .proc_node?
          if pl = node.field(Syntax::Field::Params)
            check_simple_param_list(pl, "proc literal", allow_underscore: false, diags: diags, audit: audit)
          end
        when .block?
          if pl = node.field(Syntax::Field::Params)
            check_simple_param_list(pl, "block", allow_underscore: true, diags: diags, audit: audit)
          end
        when .macro_begin?, .macro_for?, .macro_if?, .macro_unless?
          next false
        end
        true
      end
    end

    private def param_list_has_macro_or_error?(pl : Syntax::Node) : Bool
      return true if pl.has_error?
      has_macro = false
      pl.walk do |n|
        case n.kind
        when .macro_if?, .macro_unless?, .macro_for?, .macro_expression?, .macro_statement?, .macro_begin?
          has_macro = true
          next false
        end
        true
      end
      has_macro
    end

    private def check_def_param_list(pl : Syntax::Node, diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      if param_list_has_macro_or_error?(pl)
        audit.record(RuleEvidence::Incomplete, RULE_DUPLICATE_PARAM, "param.macro_or_error")
        return
      end

      seen_internal = {} of String => TextRange
      seen_external = {} of String => TextRange
      had_error = false

      pl.named_children.each do |child|
        case child.kind
        when .param?, .splat_param?, .double_splat_param?
          name_node = child.field(Syntax::Field::Name) || next
          raw_name = name_node.text
          internal = raw_name.lchop("@@").lchop('@')
          next if internal.empty? || internal == "_"

          ext_node = child.kind.param? ? child.field(Syntax::Field::ExternName) : nil
          external = if ext_node
                       ext_node.kind.string_node? ? ext_node.named_children.select(&.kind.literal_content?).join(&.text) : ext_node.text
                     else
                       internal
                     end

          if prev = seen_internal[internal]?
            diags << Diagnostic.new(
              range: name_node.range,
              severity: DiagnosticSeverity::Error,
              code: RULE_DUPLICATE_PARAM,
              message: "duplicated def parameter name: #{internal}",
              related: [DiagnosticRelated.new(@state.id, prev, "first declared here")],
            )
            audit.record(RuleEvidence::Rejected, RULE_DUPLICATE_PARAM)
            had_error = true
          else
            seen_internal[internal] = name_node.range
          end

          if !external.empty? && external != "_"
            ext_range = ext_node ? ext_node.range : name_node.range
            if prev_ext = seen_external[external]?
              unless prev_ext == seen_internal[internal]? && had_error && ext_node.nil?
                diags << Diagnostic.new(
                  range: ext_range,
                  severity: DiagnosticSeverity::Error,
                  code: RULE_DUPLICATE_PARAM,
                  message: "duplicated def parameter external name: #{external}",
                  related: [DiagnosticRelated.new(@state.id, prev_ext, "first declared here")],
                )
                audit.record(RuleEvidence::Rejected, RULE_DUPLICATE_PARAM)
                had_error = true
              end
            else
              seen_external[external] = ext_range
            end
          end
        when .block_param?
          name_node = child.field(Syntax::Field::Name) || next
          internal = name_node.text.lchop("@@").lchop('@')
          next if internal.empty? || internal == "_"
          if prev = seen_internal[internal]?
            diags << Diagnostic.new(
              range: name_node.range,
              severity: DiagnosticSeverity::Error,
              code: RULE_DUPLICATE_PARAM,
              message: "duplicated def parameter name: #{internal}",
              related: [DiagnosticRelated.new(@state.id, prev, "first declared here")],
            )
            audit.record(RuleEvidence::Rejected, RULE_DUPLICATE_PARAM)
            had_error = true
          else
            seen_internal[internal] = name_node.range
          end
        end
      end

      audit.record(RuleEvidence::Accepted, RULE_DUPLICATE_PARAM) unless had_error
    end

    private def check_simple_param_list(
      pl : Syntax::Node,
      label : String,
      *,
      allow_underscore : Bool,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      if param_list_has_macro_or_error?(pl)
        audit.record(RuleEvidence::Incomplete, RULE_DUPLICATE_PARAM, "param.macro_or_error")
        return
      end

      seen = {} of String => TextRange
      had_error = false

      pl.named_children.each do |child|
        case child.kind
        when .param?, .splat_param?, .fun_param?
          name_node = child.field(Syntax::Field::Name) || next
          name = name_node.text.lchop("@@").lchop('@')
          next if name.empty? || (allow_underscore && name == "_") || name == "_"
          if prev = seen[name]?
            diags << Diagnostic.new(
              range: name_node.range,
              severity: DiagnosticSeverity::Error,
              code: RULE_DUPLICATE_PARAM,
              message: "duplicated #{label} parameter name: #{name}",
              related: [DiagnosticRelated.new(@state.id, prev, "first declared here")],
            )
            audit.record(RuleEvidence::Rejected, RULE_DUPLICATE_PARAM)
            had_error = true
          else
            seen[name] = name_node.range
          end
        end
      end

      audit.record(RuleEvidence::Accepted, RULE_DUPLICATE_PARAM) unless had_error
    end

    # -- Invalid visibility modifiers (`decl.invalid_visibility`) -------------

    private def check_invalid_visibility(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      tree = @state.tree
      tree.root.walk do |node|
        Cooperative.checkpoint
        case node.kind
        when .macro_def?, .macro_begin?, .macro_for?, .macro_if?, .macro_unless?, .method_def?
          # Visibility modifiers are declaration-level; skip macro templates and def bodies.
          next false
        when .visibility_modifier?
          check_visibility_modifier_node(node, diags, audit)
        end
        true
      end
    end

    private def check_visibility_modifier_node(
      node : Syntax::Node,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      if node.has_error?
        audit.record(RuleEvidence::Incomplete, RULE_INVALID_VISIBILITY, "visibility.syntax_error")
        return
      end
      vis_node = node.field(Syntax::Field::Visibility) || return
      vis = vis_node.text
      target = node.named_children.find { |c| !c.kind.private? && !c.kind.protected? } || return

      case target.kind
      when .class_def?, .module_def?, .struct_def?, .enum_def?, .lib_def?, .alias_node?
        if vis == "protected"
          diags << Diagnostic.new(
            range: vis_node.range,
            severity: DiagnosticSeverity::Error,
            code: RULE_INVALID_VISIBILITY,
            message: "can only use 'private' for types",
          )
          audit.record(RuleEvidence::Rejected, RULE_INVALID_VISIBILITY)
          return
        elsif vis == "private"
          if (name_node = target.field(Syntax::Field::Name)) && global_single_segment_path?(name_node.text)
            diags << Diagnostic.new(
              range: name_node.range,
              severity: DiagnosticSeverity::Error,
              code: RULE_INVALID_VISIBILITY,
              message: "can't declare private type in the global namespace",
            )
            audit.record(RuleEvidence::Rejected, RULE_INVALID_VISIBILITY)
            return
          end
        end
        audit.record(RuleEvidence::Accepted, RULE_INVALID_VISIBILITY)
      when .const_assign?
        if vis == "protected"
          diags << Diagnostic.new(
            range: vis_node.range,
            severity: DiagnosticSeverity::Error,
            code: RULE_INVALID_VISIBILITY,
            message: "can only use 'private' for constants",
          )
          audit.record(RuleEvidence::Rejected, RULE_INVALID_VISIBILITY)
          return
        elsif vis == "private"
          if (lhs = target.field(Syntax::Field::Lhs)) && global_single_segment_path?(lhs.text)
            diags << Diagnostic.new(
              range: lhs.range,
              severity: DiagnosticSeverity::Error,
              code: RULE_INVALID_VISIBILITY,
              message: "can't declare private type in the global namespace",
            )
            audit.record(RuleEvidence::Rejected, RULE_INVALID_VISIBILITY)
            return
          end
        end
        audit.record(RuleEvidence::Accepted, RULE_INVALID_VISIBILITY)
      when .macro_def?
        if vis == "protected"
          diags << Diagnostic.new(
            range: vis_node.range,
            severity: DiagnosticSeverity::Error,
            code: RULE_INVALID_VISIBILITY,
            message: "can only use 'private' for macros",
          )
          audit.record(RuleEvidence::Rejected, RULE_INVALID_VISIBILITY)
          return
        end
        audit.record(RuleEvidence::Accepted, RULE_INVALID_VISIBILITY)
      when .annotation_def?
        diags << Diagnostic.new(
          range: vis_node.range,
          severity: DiagnosticSeverity::Error,
          code: RULE_INVALID_VISIBILITY,
          message: "can't apply visibility modifier",
        )
        audit.record(RuleEvidence::Rejected, RULE_INVALID_VISIBILITY)
      when .method_def?, .abstract_method_def?, .call?, .index_call?
        audit.record(RuleEvidence::Accepted, RULE_INVALID_VISIBILITY)
      when .macro_if?, .macro_unless?, .macro_for?, .macro_begin?, .macro_expression?, .macro_statement?
        audit.record(RuleEvidence::Incomplete, RULE_INVALID_VISIBILITY, "visibility.macro_target")
      else
        diags << Diagnostic.new(
          range: vis_node.range,
          severity: DiagnosticSeverity::Error,
          code: RULE_INVALID_VISIBILITY,
          message: "can't apply visibility modifier",
        )
        audit.record(RuleEvidence::Rejected, RULE_INVALID_VISIBILITY)
      end
    end

    private def global_single_segment_path?(text : String) : Bool
      text.starts_with?("::") && !text[2..].includes?("::")
    end
  end
end
