require "../workspace/index"
require "../workspace/vfs"
require "./analysis"
require "./locals"
require "./typing"

module Opal::IDE
  # Reference to a macro definition involved in an expansion step.
  record ExpandedMacroRef, name : String, location : Location?

  # One level of macro expansion output and the macro(s) that produced it.
  record ExpandMacroStep, source : String, macros : Array(ExpandedMacroRef)

  # Expansion sequence for one macro call, hook, or inline template at the cursor.
  record ExpandMacroEntry, original : String, steps : Array(ExpandMacroStep)

  # Protocol-free result of `Session#expand_macro` (matches `opal/expandMacro`).
  record ExpandMacroResult,
    status : String,
    message : String,
    expansions : Array(ExpandMacroEntry)

  # Native macro expansion preview over `DefMap#expansions`, `DefMapBuilder`,
  # and `IDE::Typing`.
  #
  # Works on unsaved buffers, uncompilable projects, declaration macros, hooks
  # (`inherited`, `included`, `extended`, `method_added`, `finished`), inline
  # declaration macros, statically optimized built-ins (`getter`/`property`/
  # `record`/`forward_missing_to`), value-position macro calls, and inline
  # def-body templates.
  class MacroExpand
    MAX_PREVIEW_STEPS = 8
    MAX_PREVIEW_BYTES = 256 * 1024

    HOOK_NAMES       = Set{"inherited", "included", "extended", "method_added", "finished"}
    INLINE_CST_KINDS = Set{
      Syntax::Kind::MacroIf,
      Syntax::Kind::MacroUnless,
      Syntax::Kind::MacroFor,
      Syntax::Kind::MacroExpression,
      Syntax::Kind::MacroStatement,
      Syntax::Kind::MacroBegin,
      Syntax::Kind::MacroVerbatim,
    }

    def initialize(
      @state : FileState,
      @index : Workspace::Index,
      @bodies : Bodies,
      @typing : Typing,
      @vfs : VFS,
    )
      @def_map = @typing.def_map
    end

    def expand(offset : UInt32) : ExpandMacroResult
      tree = @state.tree
      node = tree.node_at(offset, offset)

      # 1. Inside a `method_def`: check value-position macros and inline def-body
      #    templates first (unless cursor is on the `def` header itself).
      if def_node = enclosing_method_def(node)
        if res = expand_value_macro_at(node, def_node)
          return res
        end
        if res = expand_def_body_inline_at(node, def_node)
          return res
        end
        # If cursor is strictly inside the def body (past the header line) and
        # no macro matched inside it, still allow enclosing declaration macros
        # (like `record ... do ... end` or `table do ... end`) unless only a
        # class/module hook wraps it.
        if !on_header_line?(def_node, offset)
          if res = expand_stored_at(offset, allow_type_hooks: false)
            return res
          end
          return no_macro_result
        end
      end

      # 2. Innermost CST call at declaration/expression level vs stored expansions.
      #    Check whether a narrower CST call (e.g. a statically optimized
      #    `getter` inside a hooked class, or a top-level value macro like
      #    `y = pp!(x)`) beats any broader stored expansion.
      call_node = innermost_call_at(node, stop_at: enclosing_method_def(node))
      stored_hits = matching_stored_roots(offset, allow_type_hooks: true)
      stored_min_size = stored_hits.empty? ? UInt32::MAX : stored_hits.first.call_range.size

      # 2a. Value-position macro call at top level / expression context (not
      #     covered by an exact stored declaration expansion).
      if cn = call_node
        exact_stored = stored_hits.any? { |e| e.call_range == cn.range }
        if !exact_stored && cn.range.size <= stored_min_size
          # Try statically optimized built-in declaration macro first if applicable.
          if res = expand_builtin_call_at(cn)
            return res
          end
          # Try value-position macro call via inference (e.g. `y = pp!(x)`).
          if res = expand_value_macro_node(cn)
            return res
          end
          # Try on-demand declaration macro preview (catches failed/capped macros
          # so the user sees the concrete macro error instead of "no macro").
          if res = expand_decl_call_on_demand(cn)
            return res
          end
        end
      end

      # 3. Stored declaration expansions (`ExpansionStore`: declaration macros,
      #    hooks, and dynamic inline declaration macros).
      unless stored_hits.empty?
        return format_stored_expansions(stored_hits)
      end

      # 4. Statically resolved declaration-level inline macro (`{% if flag?(...) %}`).
      if inline_node = innermost_inline_macro(node, stop_at: enclosing_method_def(node))
        if res = expand_inline_on_demand(inline_node)
          return res
        end
      end

      no_macro_result
    end

    # -- stored ExpansionStore expansions -------------------------------------

    private def expand_stored_at(offset : UInt32, *, allow_type_hooks : Bool) : ExpandMacroResult?
      hits = matching_stored_roots(offset, allow_type_hooks: allow_type_hooks)
      return nil if hits.empty?
      format_stored_expansions(hits)
    end

    private def matching_stored_roots(offset : UInt32, *, allow_type_hooks : Bool) : Array(Semantics::Expansion)
      file_exps = @def_map.expansions.for_file(@state.id)
      return [] of Semantics::Expansion if file_exps.empty?

      candidates = file_exps.select do |e|
        next false unless e.parent_id.nil?
        next false unless e.call_range.touches?(offset)
        if e.macro_name == "inherited" || (e.macro_name == "finished" && type_decl_range?(e.call_range))
          next false unless allow_type_hooks
          next false unless on_range_header_line?(e.call_range, offset)
        elsif e.macro_name == "method_added"
          next false unless on_range_header_line?(e.call_range, offset)
        end
        true
      end
      return [] of Semantics::Expansion if candidates.empty?

      min_size = candidates.min_of(&.call_range.size)
      candidates.select { |e| e.call_range.size == min_size }
    end

    private def format_stored_expansions(roots : Array(Semantics::Expansion)) : ExpandMacroResult
      all_file_exps = @def_map.expansions.for_file(@state.id)
      entries = roots.map do |root|
        original = original_source_for(root)
        steps = build_stored_steps(root, all_file_exps)
        ExpandMacroEntry.new(original, steps)
      end
      ExpandMacroResult.new("ok", "", entries)
    end

    private def original_source_for(exp : Semantics::Expansion) : String
      text = @state.text
      r = exp.call_range
      return exp.macro_name if r.start > text.bytesize || r.end > text.bytesize
      raw = text.byte_slice(r.start, r.size)
      if e_header_only?(exp)
        raw.lines.first?.try(&.strip) || raw.strip
      else
        raw.strip
      end
    end

    private def e_header_only?(exp : Semantics::Expansion) : Bool
      exp.macro_name == "inherited" || exp.macro_name == "method_added" ||
        (exp.macro_name == "finished" && type_decl_range?(exp.call_range))
    end

    private def type_decl_range?(range : TextRange) : Bool
      node = @state.tree.node_at(range.start, range.end) || return false
      node.range == range && (node.kind.class_def? || node.kind.struct_def? || node.kind.module_def?)
    end

    private def build_stored_steps(
      root : Semantics::Expansion,
      all_file_exps : Array(Semantics::Expansion),
    ) : Array(ExpandMacroStep)
      steps = [] of ExpandMacroStep
      current_text = root.text
      steps << ExpandMacroStep.new(clean_source(current_text), [macro_ref_for_expansion(root)])

      # Expand nested levels (stored child expansions + statically optimized
      # built-ins emitted by this expansion, e.g. `record` -> `getter`).
      children_by_parent = Hash(UInt32, Array(Semantics::Expansion)).new { |h, k| h[k] = [] of Semantics::Expansion }
      all_file_exps.each do |e|
        if pid = e.parent_id
          children_by_parent[pid] << e
        end
      end

      active_parents = [root.id]
      (MAX_PREVIEW_STEPS - 1).times do
        break if current_text.bytesize > MAX_PREVIEW_BYTES
        level_children = [] of Semantics::Expansion
        active_parents.each { |pid| level_children.concat(children_by_parent[pid]) }

        next_text, step_macros = expand_one_nested_level(
          current_text,
          root.owner_ns,
          level_children,
          wrap_lib: root.wrap_lib?,
        )
        break unless next_text
        cleaned = clean_source(next_text)
        break if cleaned == steps.last.source
        steps << ExpandMacroStep.new(cleaned, step_macros)
        current_text = next_text
        active_parents = level_children.map(&.id)
      end

      steps
    end

    private def expand_one_nested_level(
      source : String,
      owner_ns : Semantics::TypeId,
      stored_children : Array(Semantics::Expansion),
      *,
      wrap_lib : Bool = false,
    ) : {String?, Array(ExpandedMacroRef)}
      parse_src = wrap_lib ? "#{Semantics::LIB_WRAP_PREFIX}#{source}#{Semantics::LIB_WRAP_SUFFIX}" : source
      offset_bias = wrap_lib ? Semantics::LIB_WRAP_OFFSET : 0_u32
      replacements = [] of {TextRange, String}
      used_children = Set(UInt32).new
      macros = [] of ExpandedMacroRef

      Syntax::Parser.with_tree(parse_src) do |cst|
        return {nil, macros} if cst.has_error?
        owner_kind = owner_kind_for(owner_ns)
        tree = Items::Lower.lower(cst, owner_kind, skip_dynamic_fallback: true)
        calls = [] of {Items::MacroCall, Semantics::TypeId}
        collect_calls_in_tree(tree, owner_ns, calls)

        calls.each do |(mc, call_ns)|
          # 1. Match a stored child expansion first.
          if child = stored_children.find { |c| !used_children.includes?(c.id) && c.macro_name == mc.name && (c.call_order == mc.order || c.call_text_hash == mc.text_hash) }
            used_children << child.id
            r = unbias_range(mc.range, offset_bias, source.bytesize.to_u32) || next
            replacements << {r, child.text}
            macros << macro_ref_for_expansion(child)
          elsif mc.builtin
            # 2. Expand statically optimized built-ins emitted by a macro (e.g. `record` -> `getter`).
            call_node = cst.node_at(mc.range.start, mc.range.end)
            while call_node && !call_node.kind.call?
              call_node = call_node.parent
            end
            next unless call_node && call_node.range == mc.range
            if expanded = expand_builtin_node_once(call_node, mc, call_ns)
              exp_text, ref = expanded
              r = unbias_range(mc.range, offset_bias, source.bytesize.to_u32) || next
              replacements << {r, exp_text}
              macros << ref
            end
          end
        end
      end

      # Include any unmatched stored children (e.g. hooks fired by declarations
      # emitted in *source*).
      extra_blocks = [] of String
      stored_children.each do |child|
        next if used_children.includes?(child.id)
        next if child.text.strip.empty?
        extra_blocks << "# #{child.macro_name}\n#{child.text}"
        macros << macro_ref_for_expansion(child)
      end

      return {nil, macros} if replacements.empty? && extra_blocks.empty?

      next_text = apply_replacements(source, replacements)
      unless extra_blocks.empty?
        next_text = next_text.rstrip + "\n\n" + extra_blocks.join("\n\n")
      end
      {next_text, dedupe_macro_refs(macros)}
    end

    # -- on-demand built-in & declaration macro expansion ---------------------

    private def expand_builtin_call_at(call_node : Syntax::Node) : ExpandMacroResult?
      return nil unless call_node.kind.call?
      return nil if call_node.field(Syntax::Field::Receiver)
      method = call_node.field_text(Syntax::Field::Method) || return nil
      return nil unless Semantics::DefMapBuilder::BUILTIN_NAMES.includes?(method)

      ns = @def_map.namespace_at(@state.id, call_node.start_byte)
      mc = build_macro_call_item(call_node, builtin: true) || return nil
      first = expand_builtin_node_once(call_node, mc, ns) || return nil
      first_text, first_ref = first

      steps = [ExpandMacroStep.new(clean_source(first_text), [first_ref])]
      current = first_text
      (MAX_PREVIEW_STEPS - 1).times do
        break if current.bytesize > MAX_PREVIEW_BYTES
        next_text, next_macros = expand_one_nested_level(current, ns, [] of Semantics::Expansion)
        break unless next_text
        cleaned = clean_source(next_text)
        break if cleaned == steps.last.source
        steps << ExpandMacroStep.new(cleaned, next_macros)
        current = next_text
      end

      ExpandMacroResult.new("ok", "", [ExpandMacroEntry.new(call_node.text.strip, steps)])
    end

    private def expand_builtin_node_once(
      call_node : Syntax::Node,
      mc : Items::MacroCall,
      ns : Semantics::TypeId,
    ) : {String, ExpandedMacroRef}?
      builder = @index.preview_builder
      if preview = builder.expand_call_preview(@def_map, call_node, mc, ns, @state.id)
        macro_site, res = preview
        if text = res.text
          return {text, macro_ref_for_site(macro_site)}
        end
      end

      # Fallback when stdlib is absent (or stubbed with empty macros): render
      # clean Crystal source from `Items::Lower`'s built-in lowering.
      synthesized = synthesize_builtin_source(call_node, ns) || return nil
      {synthesized, ExpandedMacroRef.new(mc.name, nil)}
    end

    private def expand_decl_call_on_demand(call_node : Syntax::Node) : ExpandMacroResult?
      mc = build_macro_call_item(call_node, builtin: false) || return nil
      ns = @def_map.namespace_at(@state.id, call_node.start_byte)
      builder = @index.preview_builder
      preview = builder.expand_call_preview(@def_map, call_node, mc, ns, @state.id) || return nil
      macro_site, res = preview
      if text = res.text
        step = ExpandMacroStep.new(clean_source(text), [macro_ref_for_site(macro_site)])
        return ExpandMacroResult.new("ok", "", [ExpandMacroEntry.new(call_node.text.strip, [step])])
      end
      msg = res.failure.try(&.message) || "macro expansion failed"
      ExpandMacroResult.new("failed", "macro '#{macro_site.item.name}' failed: #{msg}", [] of ExpandMacroEntry)
    end

    private def expand_inline_on_demand(inline_node : Syntax::Node) : ExpandMacroResult?
      ns = @def_map.namespace_at(@state.id, inline_node.start_byte)
      builder = @index.preview_builder
      res = builder.expand_inline_preview(@def_map, inline_node, ns, @state.id)
      if text = res.text
        label = inline_node_label(inline_node.kind)
        step = ExpandMacroStep.new(clean_source(text), [ExpandedMacroRef.new(label, nil)])
        return ExpandMacroResult.new("ok", "", [ExpandMacroEntry.new(inline_node.text.strip, [step])])
      end
      msg = res.failure.try(&.message) || "inline macro expansion failed"
      ExpandMacroResult.new("failed", "inline macro failed: #{msg}", [] of ExpandMacroEntry)
    end

    # -- value-position & def-body inline macro expansion ---------------------

    private def expand_value_macro_at(node : Syntax::Node?, stop_at : Syntax::Node?) : ExpandMacroResult?
      cur = node
      while c = cur
        break if stop_at && c == stop_at
        if candidate_call_node?(c)
          if res = expand_value_macro_node(c)
            return res
          end
        end
        cur = c.parent
      end
      nil
    end

    private def expand_value_macro_node(call_node : Syntax::Node) : ExpandMacroResult?
      hit = @typing.infer_at_live(@state, @bodies, call_node.start_byte) || return nil
      body, inf = hit
      expr = body.exprs.select { |e| e.kind.call? && e.range == call_node.range }.first? || return nil
      site = inf.resolutions[expr.id]?.try(&.matches).try(&.find { |m| m.site.item.kind.macro? }).try(&.site) || return nil

      locals = body.visible_bindings(call_node.start_byte).map(&.name).to_set
      scope = inf.expansion_scope(expr) || return ExpandMacroResult.new("failed", "cannot determine expansion scope for '#{site.item.name}'", [] of ExpandMacroEntry)
      res = @typing.expansion_result(site, call_node, @state.id, locals, scope)
      if text = res.text
        step = ExpandMacroStep.new(clean_source(text), [macro_ref_for_site(site)])
        return ExpandMacroResult.new("ok", "", [ExpandMacroEntry.new(call_node.text.strip, [step])])
      end
      msg = res.failure.try(&.message) || "macro expansion failed"
      ExpandMacroResult.new("failed", "macro '#{site.item.name}' failed: #{msg}", [] of ExpandMacroEntry)
    end

    private def expand_def_body_inline_at(node : Syntax::Node?, def_node : Syntax::Node) : ExpandMacroResult?
      return nil unless innermost_inline_macro(node, stop_at: def_node)
      owner_ns = @def_map.namespace_at(@state.id, def_node.start_byte)
      site = find_def_site(owner_ns, def_node) || return nil
      scope = if def_node.fields(Syntax::Field::ClassNode).any?(&.named?)
                @typing.table.metaclass(@typing.table.named(owner_ns))
              else
                @typing.table.named(owner_ns)
              end
      expanded = @typing.expand_def_body(site, def_node, owner_ns, scope)
      unless expanded
        return ExpandMacroResult.new("failed", "failed to expand inline macro in '#{site.item.name}'", [] of ExpandMacroEntry)
      end
      original = def_node.text.lines.first?.try(&.strip) || def_node.text.strip
      step = ExpandMacroStep.new(clean_source(expanded), [] of ExpandedMacroRef)
      ExpandMacroResult.new("ok", "", [ExpandMacroEntry.new(original, [step])])
    end

    private def find_def_site(owner_ns : Semantics::TypeId, def_node : Syntax::Node) : Semantics::Site?
      name_node = def_node.field(Syntax::Field::Name) || return nil
      prefix = def_node.fields(Syntax::Field::ClassNode).any?(&.named?) ? "self." : ""
      sites = @def_map[owner_ns].members["#{prefix}#{name_node.text}"]? || return nil
      sites.find { |s| s.file == @state.id && s.item.range == def_node.range } ||
        sites.find { |s| s.file == @state.id && s.item.name_range == name_node.range }
    end

    # -- static built-in fallback rendering (stdlib-free environments) --------

    private def synthesize_builtin_source(call_node : Syntax::Node, ns : Semantics::TypeId) : String?
      owner_kind = owner_kind_for(ns) || Items::ItemKind::Class
      tree = Syntax::Parser.with_tree(call_node.text) { |cst| Items::Lower.lower(cst, owner_kind) }
      return nil if tree.items.empty?
      String.build do |io|
        tree.items.each_with_index do |it, i|
          io << "\n" if i > 0
          render_synthesized_item(it, io, 0)
        end
      end
    end

    private def render_synthesized_item(it : Items::Item, io : IO, indent : Int32) : Nil
      pad = "  " * indent
      case it.kind
      when .struct?
        io << pad << "struct " << it.name << '\n'
        it.children.each { |c| render_synthesized_item(c, io, indent + 1) }
        io << pad << "end\n"
      when .instance_var?, .class_var?
        if d = it.detail
          io << pad << it.name << (it.initializer? ? " = " : " : ") << d << '\n'
        end
      when .def?
        sig = it.signature
        recv = sig.try(&.receiver)
        params = sig ? sig.params : [] of Items::Param
        ret = sig.try(&.return_type)
        io << pad << "def "
        io << recv << '.' if recv
        io << it.name
        unless params.empty?
          io << '('
          params.each_with_index do |p, idx|
            io << ", " if idx > 0
            io << p.name
            io << " : " << p.restriction if p.restriction
            io << " = " << p.default if p.default
          end
          io << ')'
        end
        io << " : " << ret if ret
        io << '\n'
        ivar_prefix = recv ? "@@" : "@"
        if it.name == "initialize"
          params.each { |p| io << pad << "  @" << p.name << " = " << p.name << '\n' if p.name }
        elsif it.name.ends_with?('=')
          base = it.name.rchop('=')
          io << pad << "  " << ivar_prefix << base << " = " << base << '\n'
        else
          base = it.name.rchop('?')
          io << pad << "  " << ivar_prefix << base << '\n'
        end
        io << pad << "end\n"
      when .macro?
        if it.name == "method_missing" && (target = it.detail)
          io << pad << "macro method_missing(call)\n"
          io << pad << "  " << target << ".{{call}}\n"
          io << pad << "end\n"
        end
      end
    end

    # -- CST & formatting helpers ---------------------------------------------

    private def enclosing_method_def(node : Syntax::Node?) : Syntax::Node?
      cur = node
      while c = cur
        return c if c.kind.method_def?
        return nil if c.kind.class_def? || c.kind.struct_def? || c.kind.module_def? || c.kind.macro_def?
        cur = c.parent
      end
      nil
    end

    private def innermost_call_at(node : Syntax::Node?, *, stop_at : Syntax::Node?) : Syntax::Node?
      cur = node
      while c = cur
        break if stop_at && c == stop_at
        return c if candidate_call_node?(c)
        cur = c.parent
      end
      nil
    end

    private def candidate_call_node?(node : Syntax::Node) : Bool
      return true if node.kind.call? || node.kind.index_call?
      if node.kind.identifier?
        parent = node.parent || return true
        return false if parent.kind.call? && parent.field(Syntax::Field::Method) == node
        return false if parent.kind.index_call? && parent.field(Syntax::Field::Method) == node
        return false if parent.kind.method_def? || parent.kind.abstract_method_def? || parent.kind.macro_def? || parent.kind.param?
        return true
      end
      false
    end

    private def innermost_inline_macro(node : Syntax::Node?, *, stop_at : Syntax::Node?) : Syntax::Node?
      cur = node
      while c = cur
        break if stop_at && c == stop_at
        return c if INLINE_CST_KINDS.includes?(c.kind)
        cur = c.parent
      end
      nil
    end

    private def on_header_line?(node : Syntax::Node, offset : UInt32) : Bool
      on_range_header_line?(node.range, offset)
    end

    private def on_range_header_line?(range : TextRange, offset : UInt32) : Bool
      return false unless range.touches?(offset)
      li = @state.line_index
      li.point(offset).line == li.point(range.start).line
    end

    private def build_macro_call_item(call_node : Syntax::Node, *, builtin : Bool) : Items::MacroCall?
      recv = call_node.kind.identifier? ? nil : call_node.field(Syntax::Field::Receiver)
      if recv && !(recv.kind.constant? || recv.kind.generic_instance_type?)
        return nil
      end
      name_node = if call_node.kind.identifier?
                    call_node
                  elsif call_node.kind.index_call?
                    call_node.field(Syntax::Field::Method) || call_node
                  else
                    call_node.field(Syntax::Field::Method) || return nil
                  end
      name = if call_node.kind.index_call?
               close = call_node.children.reverse_each.find { |c| !c.named? && c.type.starts_with?(']') }
               "[]#{close.try(&.type.lchop(']'))}"
             else
               name_node.text
             end
      block = call_node.kind.identifier? ? nil : call_node.field(Syntax::Field::Block)

      pos_count = 0
      named_keys = [] of String
      has_splat = false
      has_double_splat = false
      has_block_arg = false
      unless call_node.kind.identifier?
        arg_nodes = if args_node = call_node.field(Syntax::Field::Arguments)
                      args_node.named_children
                    else
                      call_node.named_children.reject do |c|
                        c == recv || c == name_node || c == block || (call_node.kind.index_call? && c.kind.operator?)
                      end
                    end
        arg_nodes.each do |c|
          next if c.kind.comment? || c.missing?
          if c.kind.named_expr?
            key = c.field(Syntax::Field::Name) || c.named_child(0)
            named_keys << (key ? key.text.strip('"') : "")
          elsif c.kind.splat?
            has_splat = true
          elsif c.kind.double_splat?
            has_double_splat = true
          elsif c.kind.block_argument?
            has_block_arg = true
          else
            pos_count += 1
          end
        end
      end

      Items::MacroCall.new(
        receiver: recv.try(&.text),
        name: name,
        range: call_node.range,
        name_range: name_node.range,
        block_range: block.try(&.range),
        has_block: !block.nil? || has_block_arg,
        pos_count: pos_count,
        named_keys: named_keys,
        has_splat: has_splat,
        has_double_splat: has_double_splat,
        visibility: Items::Visibility::Public,
        doc: nil,
        annotations: [] of String,
        conditions: [] of Items::Cond,
        text_hash: StableHash.hash(call_node.text),
        order: 0_u32,
        builtin: builtin,
      )
    end

    private def owner_kind_for(ns : Semantics::TypeId) : Items::ItemKind?
      case @def_map[ns].kind
      when .class?      then Items::ItemKind::Class
      when .struct?     then Items::ItemKind::Struct
      when .module?     then Items::ItemKind::Module
      when .enum?       then Items::ItemKind::Enum
      when .lib?        then Items::ItemKind::Lib
      when .c_struct?   then Items::ItemKind::CStruct
      when .c_union?    then Items::ItemKind::CUnion
      when .annotation? then Items::ItemKind::Annotation
      else                   nil
      end
    end

    private def collect_calls_in_tree(
      tree : Items::ItemTree,
      ns : Semantics::TypeId,
      dest : Array({Items::MacroCall, Semantics::TypeId}),
    ) : Nil
      tree.macro_calls.each { |mc| dest << {mc, ns} }
      collect_calls_in_items(tree.items, ns, dest)
    end

    private def collect_calls_in_items(
      items : Array(Items::Item),
      ns : Semantics::TypeId,
      dest : Array({Items::MacroCall, Semantics::TypeId}),
    ) : Nil
      items.each do |it|
        next unless it.kind.namespace?
        child_ns = if h = it.header
                     @def_map.lookup_path(h.path.join("::"), h.global ? Semantics::DefMap::PROGRAM : ns, file: @state.id) || ns
                   else
                     ns
                   end
        it.macro_calls.each { |mc| dest << {mc, child_ns} }
        collect_calls_in_items(it.children, child_ns, dest)
      end
    end

    private def unbias_range(range : TextRange, bias : UInt32, limit : UInt32) : TextRange?
      return nil if range.start < bias || range.end < bias
      s = range.start - bias
      e = range.end - bias
      return nil if e > limit || s > e
      TextRange.new(s, e)
    end

    private def apply_replacements(source : String, replacements : Array({TextRange, String})) : String
      return source if replacements.empty?
      sorted = replacements.sort_by { |(r, _)| r.start }
      # Skip any overlapping inner replacement already covered by an outer one.
      non_overlapping = [] of {TextRange, String}
      sorted.each do |entry|
        if prev = non_overlapping.last?
          next if entry[0].start < prev[0].end
        end
        non_overlapping << entry
      end
      String.build do |io|
        pos = 0_u32
        non_overlapping.each do |(r, rep)|
          io << source.byte_slice(pos, r.start - pos) if r.start > pos
          io << rep
          pos = r.end
        end
        io << source.byte_slice(pos) if pos < source.bytesize
      end
    end

    private def macro_ref_for_expansion(exp : Semantics::Expansion) : ExpandedMacroRef
      if exp.macro_name.starts_with?("{%") || exp.macro_name.starts_with?("{{")
        ExpandedMacroRef.new(exp.macro_name, nil)
      else
        macro_ref_for_site(exp.macro_site, exp.macro_name)
      end
    end

    private def macro_ref_for_site(site : Semantics::Site, name : String = site.item.name) : ExpandedMacroRef
      ExpandedMacroRef.new(name, Location.new(site.file, site.item.name_range))
    end

    private def dedupe_macro_refs(refs : Array(ExpandedMacroRef)) : Array(ExpandedMacroRef)
      seen = Set({String, FileId?, UInt32?}).new
      refs.select { |r| seen.add?({r.name, r.location.try(&.file), r.location.try(&.range.start)}) }
    end

    private def inline_node_label(kind : Syntax::Kind) : String
      case kind
      when .macro_for?        then "{% for %}"
      when .macro_if?         then "{% if %}"
      when .macro_unless?     then "{% unless %}"
      when .macro_expression? then "{{ }}"
      when .macro_begin?      then "{% begin %}"
      when .macro_verbatim?   then "{% verbatim %}"
      else                         "{% %}"
      end
    end

    private def clean_source(text : String) : String
      lines = text.lines.map(&.rstrip)
      while !lines.empty? && lines.first.empty?
        lines.shift
      end
      while !lines.empty? && lines.last.empty?
        lines.pop
      end
      return "" if lines.empty?
      collapsed = [] of String
      prev_blank = false
      lines.each do |l|
        if l.empty?
          collapsed << l unless prev_blank
          prev_blank = true
        else
          collapsed << l
          prev_blank = false
        end
      end
      min_indent = collapsed.reject(&.empty?).min_of? { |l| l.size - l.lstrip.size } || 0
      if min_indent > 0
        collapsed.map! { |l| l.empty? ? l : l[min_indent..] }
      end
      collapsed.join('\n')
    end

    private def no_macro_result : ExpandMacroResult
      ExpandMacroResult.new("failed", "no macro expansion at cursor", [] of ExpandMacroEntry)
    end
  end
end
