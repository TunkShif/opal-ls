module Opal::Types
  class Infer
    # -- ivars ------------------------------------------------------------------

    @ivar_cache = {} of String => TyId
    @self_receiver_bindings : Hash(TyId, TyId)? = nil

    # Concrete receiver generic bindings for the enclosing body (empty when
    # `self_type` is uninstantiated, unknown, or non-named). Used so ivars
    # and type expressions inside summarized bodies (`[] of V`, `x.as(V)`)
    # resolve directly in caller space.
    private def self_receiver_bindings : Hash(TyId, TyId)
      @self_receiver_bindings ||= begin
        if owner = owner_type_id
          st = @table[self_for(@ctx.self_type)]
          if st.kind.named? && (sid = st.def_id) && st.args.size == map[sid].type_params.size
            bindings = @table.generic_bindings_for(sid, st.args, owner)
            concrete = bindings.reject { |k, v| v == k || @table.unknown?(v) }
            concrete.empty? ? Subst::EMPTY : concrete
          else
            Subst::EMPTY
          end
        else
          Subst::EMPTY
        end
      end
    end

    # Declared ivar type from the owner and its ancestors: `@x : T`,
    # accessor macros, `def initialize(@x : T)`.
    private def ivar_type(name : String, class_var : Bool) : TyId
      @ivar_cache[name] ||= begin
        t = lookup_ivar_type(owner_type_id, name, class_var)
        if !class_var && !@table.unknown?(t)
          t = Subst.apply(@table, t, self_receiver_bindings)
        end
        t
      end
    end

    private def lookup_ivar_type(owner : Semantics::TypeId?, name : String, class_var : Bool) : TyId
      Infer.ivar_type(map, @table, owner, name, class_var, @ctx,
        summaries: @summaries, source_loader: @source_loader,
        macro_expander: @macro_expander, def_body_expander: @def_body_expander)
    end

    private def owner_type_id : Semantics::TypeId?
      @ctx.ns == Semantics::DefMap::PROGRAM ? nil : @ctx.ns
    end

    def self.ivar_type(
      map : Semantics::DefMap,
      table : TypeTable,
      owner : Semantics::TypeId?,
      name : String,
      class_var : Bool,
      ctx : DefContext,
      *,
      summaries : Summaries? = nil,
      source_loader : SourceLoader? = nil,
      macro_expander : MacroExpander? = nil,
      def_body_expander : DefBodyExpander? = nil,
    ) : TyId
      return table.unknown unless owner
      kind = class_var ? Items::ItemKind::ClassVar : Items::ItemKind::InstanceVar
      map.ancestors(owner).each do |anc|
        info = map[anc]
        types = [] of TyId
        assigned = [] of Semantics::Site
        if sites = info.members[name]?
          # The compiler's type replaces a guess from an initializer's value.
          compiled = sites.any? { |s| s.item.kind == kind && s.item.origin.compiler? }
          sites.each do |site|
            next unless site.item.kind == kind
            next if compiled && site.item.initializer?
            if site.item.origin.assigned_or_param?
              assigned << site
              next
            end
            if d = site.item.detail
              t = if site.item.initializer?
                    v = value_text_type(d, table, anc, info.type_params, source_loader: source_loader, file: site.file)
                    table.unknown?(v) ? ivar_init_expr_type(site, d, map, table, anc, class_var, summaries, source_loader, macro_expander, def_body_expander: def_body_expander) : v
                  else
                    v = TypeExprParser.parse(d, table, anc, info.type_params, file: site.file)
                    table.unknown?(v) ? value_text_type(d, table, anc, info.type_params, source_loader: source_loader, file: site.file) : v
                  end
              types << table.virtualize(t) unless table.unknown?(t)
            end
          end
        end
        # `def initialize(@x : T)` params.
        unless class_var
          summaries.try &.note_call_name("initialize")
          info.members["initialize"]?.try &.each do |site|
            site.item.signature.try &.params.each do |p|
              next unless p.name == name && (r = p.restriction)
              t = TypeExprParser.parse(r, table, anc, info.type_params, file: site.file)
              types << table.virtualize(t) unless table.unknown?(t)
            end
          end
        end
        return table.union(types) unless types.empty?
        unless assigned.empty?
          return assigned_ivar_type(map, table, anc, name, class_var, assigned,
            summaries: summaries, source_loader: source_loader,
            macro_expander: macro_expander, def_body_expander: def_body_expander)
        end
      end
      table.unknown
    end

    # Infers a class-level or def-body `@x = expr` / `@@x = expr` or untyped
    # accessor / `record` default through `Summaries#ivar_init`, matching
    # `const_expr_type`. Class-body `@x = expr` and `property`/`getter`
    # defaults evaluate with metaclass `self`; built-in `record` defaults and
    # instance-def assignments evaluate with instance `self` (`def self.*`
    # assignments use metaclass `self`).
    private def self.ivar_init_expr_type(
      site : Semantics::Site,
      text : String,
      map : Semantics::DefMap,
      table : TypeTable,
      anc : Semantics::TypeId,
      class_var : Bool,
      summaries : Summaries?,
      source_loader : SourceLoader?,
      macro_expander : MacroExpander?,
      *,
      def_body_expander : DefBodyExpander? = nil,
      def_self : Bool = false,
      enclosing_sig : Items::Signature? = nil,
    ) : TyId
      return literal_expr_type(text, table, anc) unless summaries
      return table.unknown if text.bytesize > MAX_CONST_BYTES
      info = map[anc]
      inst_t = table.named(anc, table.owner_type_params(anc))
      self_t = if def_self
                 site.item.doc.try(&.starts_with?("self.")) ? table.metaclass(inst_t) : inst_t
               else
                 record_initializer?(site, info, class_var) ? inst_t : table.metaclass(inst_t)
               end
      summaries.ivar_init(site, self_t) do
        wrapped = if def_src = enclosing_def_init_source(site, text, enclosing_sig)
                    tparams = info.type_params + enclosing_sig.not_nil!.free_vars
                    Syntax::Parser.with_tree(def_src) do |tree|
                      next nil.as(Summaries::Summary?) if tree.has_error?
                      def_node = tree.root.named_children.first?
                      next nil.as(Summaries::Summary?) unless def_node && def_node.kind.method_def?
                      ctx = DefContext.new(anc, self_t, tparams)
                      inner = Infer.new(HIR::LowerBody.lower(def_node), ctx, table)
                      inner.source_loader = source_loader
                      inner.summaries = summaries
                      inner.summarising = false
                      inner.macro_expander = macro_expander
                      inner.def_body_expander = def_body_expander
                      inner.file = site.file
                      inner.with_tree(tree).run
                      Summaries::Summary.new(inner.return_type, [] of TyId).as(Summaries::Summary?)
                    end
                  end
        next wrapped if wrapped
        with_initializer_rhs(text) do |rhs, tree|
          ctx = DefContext.new(anc, self_t, info.type_params)
          inner = Infer.new(HIR::LowerBody.lower(rhs), ctx, table)
          inner.source_loader = source_loader
          inner.summaries = summaries
          inner.summarising = true
          inner.macro_expander = macro_expander
          inner.def_body_expander = def_body_expander
          inner.file = site.file
          inner.with_tree(tree).run
          Summaries::Summary.new(inner.return_type, [] of TyId)
        end
      end.returns.tap { |t| return table.unknown if t == table.pending }
    end

    private def self.enclosing_def_signature(map : Semantics::DefMap, owner : Semantics::TypeId, site : Semantics::Site) : Items::Signature?
      def_name = site.item.doc || return nil
      sites = map[owner].members[def_name]? || return nil
      def_site = sites.find { |s| s.item.kind.def? && s.file == site.file && s.item.range.covers?(site.item.range) }
      def_site.try(&.item.signature)
    end

    # When a def-body ivar assignment RHS references a parameter name of its
    # enclosing def, wraps it in a synthetic `def __ivar_init(...)` so
    # parameter restrictions, chained defaults, and method shadowing apply.
    private def self.enclosing_def_init_source(site : Semantics::Site, text : String, sig : Items::Signature?) : String?
      return nil unless sig && !sig.params.empty?
      is_param = site.item.origin.param?
      relevant = sig.params.select { |p| !is_param || p.range.start < site.item.range.start }
      return nil if relevant.empty?
      mentions = relevant.any? do |p|
        name = p.name.try(&.lchop("@@").lchop('@'))
        name && !name.empty? && text.includes?(name)
      end
      return nil unless mentions
      parts = [] of String
      relevant.each do |p|
        local = p.name.try(&.lchop("@@").lchop('@'))
        case p.kind
        in .splat?
          parts << (local && !local.empty? ? "*#{local}" : "*")
        in .double_splat?
          next unless local && !local.empty?
          parts << "**#{local}"
        in .block?
          next unless local && !local.empty?
          s = "&#{local}"
          s += " : #{p.restriction}" if p.restriction
          parts << s
        in .positional?
          next unless local && !local.empty?
          s = local
          s += " : #{p.restriction}" if p.restriction
          s += " = #{p.default}" if p.default
          parts << s
        end
      end
      return nil if parts.empty?
      "def __ivar_init(#{parts.join(", ")})\n#{text}\nend\n"
    end

    private def self.record_initializer?(site : Semantics::Site, info : Semantics::TypeInfo, class_var : Bool) : Bool
      return false if class_var
      return false unless builtin_macro_item?(site.item)
      info.sites.any? { |s| builtin_macro_item?(s.item) && s.item.kind.struct? }
    end

    private def self.builtin_macro_item?(item : Items::Item) : Bool
      item.builtin_macro_item?
    end

    private def self.with_initializer_rhs(text : String, &)
      {"__v = (#{text})", "__v = #{text}"}.each do |src|
        tree = Syntax::Parser.parse(src)
        rhs = tree.root.named_child(0).try(&.field(Syntax::Field::Rhs))
        if rhs && !rhs.has_error?
          begin
            return yield rhs, tree
          ensure
            tree.dispose
          end
        end
        tree.dispose
      end
      nil
    end

    # Type of an undeclared ivar from its `@x = v` assignments in defs
    # (type_inference.md rules 1-5): literals, `T.new`, class-method calls
    # with a declared return, restricted or defaulted params. Unknown if
    # any assignment can't be typed by these rules (the compiler would
    # reject the program). Nil joins in when some `initialize` of the type
    # doesn't assign it (or the type has none, for ivars only set later).
    def self.assigned_ivar_type(map : Semantics::DefMap, table : TypeTable, owner : Semantics::TypeId,
                                name : String, class_var : Bool, sites : Array(Semantics::Site),
                                *, summaries : Summaries? = nil, source_loader : SourceLoader? = nil,
                                macro_expander : MacroExpander? = nil,
                                def_body_expander : DefBodyExpander? = nil) : TyId
      info = map[owner]
      types = [] of TyId
      sites.each do |site|
        t = assigned_value_type(map, table, owner, site, class_var,
          summaries: summaries, source_loader: source_loader,
          macro_expander: macro_expander, def_body_expander: def_body_expander)
        return table.unknown if table.unknown?(t)
        types << t
      end
      unless class_var
        # Nil unless every `initialize` of the type assigns it unconditionally
        # (`@x ||= v` / `@x &&= v` read `@x` before writing, so `@x` stays nilable).
        summaries.try &.note_call_name("initialize")
        inits = (info.members["initialize"]? || [] of Semantics::Site).select(&.item.kind.def?)
        all_init = !inits.empty? && inits.all? do |i|
          sites.any? { |s| !s.item.origin.op_assigned? && s.file == i.file && i.item.range.covers?(s.item.range) }
        end

        types << table.nil_ty unless all_init
      else
        # Class vars are nil until assigned unless assigned at the type
        # level (those are declarations, handled above).
        types << table.nil_ty
      end
      table.union(types)
    end

    private def self.assigned_value_type(map : Semantics::DefMap, table : TypeTable, owner : Semantics::TypeId,
                                         site : Semantics::Site, class_var : Bool,
                                         *, summaries : Summaries? = nil, source_loader : SourceLoader? = nil,
                                         macro_expander : MacroExpander? = nil,
                                         def_body_expander : DefBodyExpander? = nil) : TyId
      text = site.item.detail || ""
      tparams = map[owner].type_params
      if text.starts_with?(": ")
        return TypeExprParser.parse(text[2..], table, owner, tparams, file: site.file)
      end
      v = (text.starts_with?("= ") ? text[2..] : text).strip
      return table.unknown if v.empty? || v == "?"
      t = value_text_type(v, table, owner, tparams, source_loader: source_loader, file: site.file)
      return t unless table.unknown?(t)
      if summaries
        enclosing_sig = enclosing_def_signature(map, owner, site)
        return ivar_init_expr_type(site, v, map, table, owner, class_var, summaries, source_loader, macro_expander,
          def_body_expander: def_body_expander, def_self: true, enclosing_sig: enclosing_sig)
      end
      t = literal_expr_type(v, table, owner)
      return t unless table.unknown?(t)
      # Fallback without summaries: `Type.method(...)` with a declared return
      # or `new` (skipping bare generics whose type args need full inference).
      if call = parse_type_call(v, table, owner, tparams, file: site.file)
        tt, method = call
        tr = table[tt]
        return table.unknown unless tr.kind.named?
        id = tr.def_id.not_nil!
        if method == "new"
          bare = tr.args.empty? && !map[id].type_params.empty?
          return table.unknown if bare || custom_new?(table, tt, v, source_loader: source_loader)
          return tt
        end
        class_sites = map.lookup_class_member(id, method)
        class_sites.each do |(csite, site_owner)|
          next unless csite.item.kind.def?
          r = csite.item.signature.try(&.return_type) || next
          ret = TypeExprParser.parse(r, table, site_owner, map[site_owner].type_params, tt, file: csite.file)
          if site_owner == id && !tr.args.empty? && tr.args.size == map[id].type_params.size
            sub_bindings = {} of TyId => TyId
            map[id].type_params.each_with_index { |p, i| sub_bindings[table.type_param(p, id)] = tr.args[i] }
            ret = Subst.apply(table, ret, sub_bindings)
          end
          return ret
        end
        # Constructor-like class method without a return type whose body
        # ends in `new(...)` (the book's rule 4 body case).
        class_sites.each do |(csite, _)|
          return tt if csite.item.kind.def? && class_method_news?(csite, source_loader)
        end
      end
      table.unknown
    end

    # Literal values (`[1]`, `{1, "a"}`, `cond ? 1.5 : nil`, `1..2`) typed
    # by inferring the text as a small body without calls into other
    # code: only literals, collections, and `?:`/`||` joins of them.
    # Rule 1 of type_inference.md (and its literal-only spirit).
    def self.literal_expr_type(text : String, table : TypeTable, owner : Semantics::TypeId) : TyId
      return table.unknown if text.size > 512
      Syntax::Parser.with_tree("__v = (#{text})") do |tree|
        rhs = tree.root.named_child(0).try(&.field(Syntax::Field::Rhs)) || return table.unknown
        return table.unknown if rhs.has_error?
        body = HIR::LowerBody.lower(rhs)
        return table.unknown unless literal_value?(body, body.root)
        ctx = DefContext.new(owner, table.unknown, [] of String)
        inf = Infer.new(body, ctx, table).run
        t = inf.type_of(body.root)
        table.unknown?(t) ? table.unknown : t
      end
    end

    # Literal forms: literals, collections of them, boolean/comparison ops
    # on them, and `?:`/`if` branch values (the condition can be anything).
    private def self.literal_value?(body : HIR::Body, id : HIR::ExprId) : Bool
      e = body.expr(id)
      case e.kind
      when .literal?, .nop?, .not? then true
      when .and?, .or?             then e.children.all? { |c| literal_value?(body, c) }
      when .collection?            then e.children.all? { |c| literal_value?(body, c) } && e.named_args.all? { |(_, v)| literal_value?(body, v) }
      when .if?, .unless?          then e.children.size == 3 && literal_value?(body, e.children[1]) && literal_value?(body, e.children[2])
      when .seq?                   then e.children.last?.try { |c| literal_value?(body, c) } || false
      when .call?
        name = e.name || return false
        return true if name.in?("is_a?", "nil?", "responds_to?")
        return false unless e.block.nil? && e.named_args.empty?
        COMPARISONS.includes?(name) && e.children.size == 1 &&
          (e.receiver.try { |r| literal_value?(body, r) } || false) &&
          literal_value?(body, e.children[0])
      else false
      end
    end

    # Constructor-like class methods (`def self.build; new; end`) are recognised
    # from the def's CST loaded via *source_loader* (no global callback).
    private def self.class_method_news?(site : Semantics::Site, source_loader : SourceLoader?) : Bool
      node = source_loader.try(&.call(site)) || return false
      body = node.field(Syntax::Field::Body) || return false
      last = body.named_children.last? || return false
      (last.kind.call? && last.field(Syntax::Field::Receiver).nil? && last.field_text(Syntax::Field::Method) == "new") ||
        (last.kind.identifier? && last.text == "new")
    end
  end
end
