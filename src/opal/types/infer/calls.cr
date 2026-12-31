module Opal::Types
  class Infer
    # Fallback per-Infer yield cache used only when `@summaries` is nil.
    @yields_cache = {} of {Int32, TextRange, UInt32} => Summaries::YieldInfo

    # By receiver type and member key (`#overridden_below?`).
    @overridden_below = {} of {Semantics::TypeId, String} => Bool

    private def yield_info(site : Semantics::Site) : Summaries::YieldInfo
      if cache = @summaries
        return cache.yield_info(site) { compute_yield_info(site) }
      end
      @yields_cache[{site.file.value.to_i32, site.item.range, site.item.fact_key}] ||= compute_yield_info(site)
    end

    private def compute_yield_info(site : Semantics::Site) : Summaries::YieldInfo
      node = @source_loader.try(&.call(site))
      node ? inspect_def_yields(node) : Summaries::YieldInfo.new(true, true, false)
    end

    private def yields?(site : Semantics::Site) : Bool
      yield_info(site).has_yield
    end

    # True when a def's body (or `&block : ... -> _` param) may observe the
    # return value of a passed block. False for statement-only yielders such as
    # `times`, `tap`, and `while`-loop `each` methods.
    private def block_value_used?(site : Semantics::Site, sig : Items::Signature?) : Bool
      if sig && sig.params.any? { |p| p.kind.block? && p.restriction.try(&.rstrip.ends_with?('_')) }
        return true
      end
      yield_info(site).value_used
    end

    # Walks *node*'s CST once for `yield` expressions (detecting whether any
    # yield exists, whether any yield's return value may be observed, and
    # whether any `with x yield` appears), skipping nested defs/types,
    # comments, and strings.
    private def inspect_def_yields(node : Syntax::Node) : Summaries::YieldInfo
      has_yield = false
      value_used = Infer.def_body_needs_expansion?(node)
      with_recv = false
      node.walk do |n|
        if n != node && (n.kind.method_def? || n.kind.macro_def? || n.kind.class_def? || n.kind.struct_def? || n.kind.module_def?)
          next false
        end
        if n.kind.yield?
          has_yield = true
          with_recv = true unless n.field(Syntax::Field::With).nil?
          value_used ||= yield_node_value_used?(n, node)
        elsif n.kind.expressions? && (branch = n.tree.macro_branch(n))
          sub = inspect_def_yields(branch.root)
          has_yield ||= sub.has_yield
          with_recv ||= sub.with_recv
          value_used ||= sub.value_used
          next false
        elsif n.kind.macro_content?
          text = n.text
          if Syntax::Scan.contains_keyword?(text, "yield")
            has_yield = true
            value_used = true
            with_recv = true if Syntax::Scan.contains_keyword?(text, "with")
          end
          next false
        end
        true
      end
      Summaries::YieldInfo.new(has_yield, value_used, with_recv)
    end

    # True when a `yield` CST node's return value could be observed (assigned,
    # passed as an argument, tested in a condition, or returned from the def).
    # False for statement-only yields (non-final expression in a sequence,
    # `while`/`until` loop body, `ensure` clause, or `: Nil`/`: Void` def tail).
    private def yield_node_value_used?(y : Syntax::Node, root : Syntax::Node) : Bool
      cur = y
      while p = cur.parent
        if p == root
          return !method_def_discards_return?(root)
        end
        case p.kind
        when .while?, .until?
          return cur == p.field(Syntax::Field::Cond)
        when .ensure?
          return false
        when .expressions?
          last = nil.as(Syntax::Node?)
          p.named_children.each { |c| last = c unless c.kind.comment? }
          return false if last && cur != last
          cur = p
        when .if?, .unless?, .elsif?, .case?
          return true if cur == p.field(Syntax::Field::Cond)
          cur = p
        when .when?
          return true if cur != p.field(Syntax::Field::Body)
          cur = p
        when .else?, .then?, .begin?, .rescue?
          cur = p
        else
          return true
        end
      end
      true
    end

    private def method_def_discards_return?(node : Syntax::Node) : Bool
      return false unless node.kind.method_def?
      ret = node.field_text(Syntax::Field::Type) || return false
      s = ret.strip
      s == "Nil" || s == "::Nil" || s == "Void" || s == "::Void"
    end

    # -- calls --------------------------------------------------------------------

    private def visit_call(e : HIR::Expr) : TyId
      t = visit_call_value(e)
      # `break v` in the call's block: v is also a possible value.
      if cfg.merges.has_key?(e.id)
        b = merge_type(e.id)
        return join(t, b) unless b == @table.no_return
      end
      t
    end

    private def visit_call_value(e : HIR::Expr) : TyId
      recv_t = e.receiver.try { |r| operand(r) }
      args = e.children.map { |c| operand(c) }
      block_ret = e.block.try { |b| block_value(b) }
      name = e.name || return block_ret || @table.unknown

      # Built-in pseudo-methods.
      case name
      when "as"
        return e.type_text.try { |t| @table.virtualize(parse_type(t, e)) } || @table.unknown
      when "as?"
        return e.type_text.try { |t| @table.nilable(@table.virtualize(parse_type(t, e))) } || @table.unknown
      when "is_a?", "nil?", "responds_to?", "==", "!=", "===", "<", ">", "<=", ">=", "!"
        if name.in?("is_a?", "nil?", "responds_to?")
          return @table.named!("Bool")
        end
      when "not_nil!"
        return recv_t ? @table.without_nil(recv_t) : @table.unknown
      when "typeof", "sizeof", "instance_sizeof", "pointerof"
        return name == "pointerof" ? (args[0]?.try { |a| @table.named?("Pointer", [a]) } || @table.unknown) : (name == "typeof" ? @table.unknown : @table.named!("Int32"))
      end

      # `Array::FlattenHelper.element_type(x)` recursively flattens nested
      # arrays; `Enumerable.element_type(x)` / `Iterator.element_type(x)` /
      # `Indexable.element_type(x)` return what `x` yields from `each`.
      if name == "element_type" && args.size == 1 && recv_t && (element_receiver = @table[recv_t]).kind.metaclass?
        inner = @table[element_receiver.args[0]]
        if inner.kind.named? && (rid = inner.def_id)
          rname = map[rid].full_name
          if rname == "Array::FlattenHelper"
            ft = flatten_element(args[0])
            return ft unless @table.unknown?(ft)
          elsif rname.in?("Enumerable", "Iterator", "Indexable")
            if (et = enumerable_element(args[0])) && !@table.unknown?(et)
              return et
            end
          end
        end
      end

      if name == "try" && recv_t && e.block
        return @table.pending if recv_t == @table.pending
        # `x.try { |v| ... }`: v is x without Nil. The block runs for the
        # non-nil members (`Object#try`), `Nil#try` returns nil. With an
        # unknown receiver the result is still the block's value or nil.
        inner = block_ret || @table.unknown
        if @table.unknown?(recv_t)
          return @table.unknown?(inner) ? inner : @table.nilable(inner)
        end
        members = @table.members(recv_t)
        has_nil = members.any? { |m| @table.nil_type?(m) }
        return nil_t if members.all? { |m| @table.nil_type?(m) }
        return inner if @table.unknown?(inner) || !has_nil
        return @table.nilable(inner)
      end

      if (r = redef_call(e))
        return r
      end

      if (lt = lib_member_call(receiver_type_of(e), name, e))
        return lt
      end

      # `obj.@x`: the receiver's ivar.
      if name.starts_with?('@') && recv_t
        return @table.pending if recv_t == @table.pending
        ivar_owner = @table[recv_t].def_id
        return ivar_owner && @table[recv_t].kind.named? ? lookup_ivar_type(ivar_owner, name, false) : @table.unknown
      end

      recv_t ||= implicit_receiver(e)
      # A call whose receiver is still a provisional fixed-point seed (`Pending`)
      # stays `Pending` (bottom) rather than jumping to `Unknown` (top), keeping
      # recursive expressions like `pong(n - 1) + 1` monotone across SCC passes.
      return @table.pending if recv_t == @table.pending
      receiver_type = recv_t || implicit_self(e)
      if name == "value" && args.empty? && (rt = @table[receiver_type]).kind.named? && map[rt.def_id.not_nil!].kind.enum?
        return enum_base(rt.def_id.not_nil!)
      end
      res = resolve_call(e)
      rt = @table[receiver_type]
      if name == "new" && rt.kind.metaclass?
        @resolutions[e.id] = res
        return constructor_return(e, res, rt.args[0], block_ret)
      end
      @resolutions[e.id] = res
      if (et = expansion_call_type(e, res))
        return et
      end
      if b = builtin_return(res, receiver_type, name, args)
        @builtin_calls << e.id
        return b
      end
      if (u = type_union_op(receiver_type, name, args))
        @builtin_calls << e.id
        return u
      end
      # Crystal intercepts `Tuple#[](int_lit)` and `NamedTuple#[](sym_or_str_lit)`
      # before dispatching to the runtime `def []` / `fetch` overloads.
      if stdlib_candidates?(res) && (ti = structural_literal_index(e, receiver_type, name))
        return ti
      end
      declared = return_type_of(runtime_dispatch_resolution(e, receiver_type, name, res), block_ret)
      if @table.unknown?(declared)
        # Number operators whose resolved stdlib bodies don't summarise
        # (`Float#//`, macro-generated `Int#/`), then comparisons: `==`,
        # `<`, ... are Bool in practice (declared returns win above).
        # `generated_method` covers a `call`/`arity` resolved to a proc
        # typedef's `Proc` methods: `R` cannot bind through the typedef,
        # so the proc kind answers instead.
        if prim = primitive_op(receiver_type, name, args) || generated_method(receiver_type, name, args)
          @builtin_calls << e.id
          return prim
        end
        return @table.named!("Bool") if COMPARISONS.includes?(name) && args.size == 1 && !res.candidates.empty?
      end
      # Contracts only fill in what resolution could not type, and only
      # for stdlib owners (user code overriding `sum` keeps its type).
      if partially_unknown?(declared) && stdlib_candidates?(res) && (c = contract(e, receiver_type, name, args, block_ret))
        return c
      end
      declared
    end

    # `Foo.new(...)`: a hand-written `self.new` returns what its body
    # does, the `new` generated from an `initialize` the instance, with
    # generic args bound from the arguments (`MyBox.new(1)` →
    # MyBox(Int32)). When no constructor fits, still the instance (the
    # compiler reports the call).
    private def constructor_return(call : HIR::Expr, res : CallResolution, inst : TyId, block_ret : TyId?) : TyId
      return instance_from_initialize(call, inst) if res.candidates.empty?
      types = res.candidates.map do |c|
        if c.item.name == "initialize"
          instance_from_initialize(call, inst)
        else
          declared_return(c, block_ret) || return @table.unknown
        end
      end
      union_or_unknown(types)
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

    private def instance_from_initialize(call : HIR::Expr, inst : TyId) : TyId
      it = @table[inst]
      return inst unless it.kind.named? && it.args.empty?
      def_id = it.def_id.not_nil!
      tparams = map[def_id].type_params
      return inst if tparams.empty?
      open = @table.named(def_id, @table.owner_type_params(def_id))
      open_args = @table[open].args
      inits = Constructors.of(map, def_id).select(&.generated?).compact_map do |ctor|
        MethodMatch.new(ctor.site || next, ctor.owner, generic_bindings_for(def_id, open_args, ctor.owner))
      end
      res = resolver.resolve([{open, inits}], call_site(call))
      bindings = {} of TyId => TyId
      res.candidates.each do |c|
        sig = c.match.site.item.signature || next
        tscope = @table.param_scope(c.match.owner, sig.free_vars, c.match.site.item.object_id)
        (c.arg_params + c.named_params).each_with_index do |pi, i|
          next unless pi && (a = c.effective_arg_type(i))
          param = sig.params[pi]
          next if @table.unknown?(a) || !param.kind.positional?
          if r = param.restriction
            pattern = TypeExprParser.parse(r, @table, c.match.owner, tscope, file: c.match.site.file)
            pattern = Subst.apply(@table, pattern, c.match.bindings) if c.match.owner != def_id
          elsif c.match.owner == def_id && (name = param.name)
            pattern = constructor_field_pattern(c.match.site, def_id, name) || next
          else
            next
          end
          Subst.unify(@table, pattern, as_ancestor(a, pattern), bindings)
        end
      end
      args = tparams.map { |p| bindings[@table.type_param(p, def_id)]? }
      return inst if args.any?(&.nil?)
      @table.named(def_id, args.compact)
    end

    # An unrestricted constructor parameter can still determine the
    # owner's type arguments through a declared field. Only direct writes
    # from that parameter count, never an unrelated local of the same name.
    private def constructor_field_pattern(site : Semantics::Site, owner : Semantics::TypeId, name : String) : TyId?
      field = name
      unless name.starts_with?('@')
        node = @source_loader.try(&.call(site)) || return nil
        body = @summaries.try(&.prepared_bodies.fetch(site.file, node, map.flags).body) || HIR::LowerBody.lower(node)
        binding = body.bindings.find { |b| b.kind.param? && b.name == name } || return nil
        return nil if binding.references.any?(&.kind.write?)
        write = body.exprs.find do |e|
          e.kind.assign? && e.children.size == 2 && body.expr(e.children.first).kind.instance_var? &&
            body.expr(e.children.last).binding == binding.id
        end
        return nil unless write
        field = body.expr(write.children.first).name || return nil
      end
      info = map[owner]
      info.members[field]?.try &.each do |decl|
        item = decl.item
        next unless item.kind.instance_var? && !item.origin.assigned_or_param? && !item.initializer?
        text = item.detail || next
        return TypeExprParser.parse(text, @table, owner, info.type_params, file: decl.file)
      end
      nil
    end

    private def receiver_type_of(e : HIR::Expr) : TyId?
      e.receiver.try { |r| operand(r) }
    end

    # Calls into C bindings (c_bindings/*.md): `Lib.fun(...)` returns the
    # fun's declared type (`Void` → Nil), `Lib.var` / `Lib.var = v` a
    # `$var`, and `struct.field` / `struct.field = v` on lib structs and
    # unions the field type. Arguments are not checked: C calls convert
    # them implicitly (`to_unsafe`, numbers), and only the name and the
    # arity matter (variadic funs take any extra). The declaration is
    # recorded as the call's resolution (Unique), so navigation, hover,
    # references and rename treat it like a method.
    private def lib_member_call(recv : TyId?, name : String, e : HIR::Expr) : TyId?
      r = @table[recv || return nil]
      if r.kind.metaclass? && (lt = @table[r.args[0]]).kind.named?
        lib_id = lt.def_id.not_nil!
        return nil unless map[lib_id].kind.lib?
        base = name.rchop('=')
        map[lib_id].members[base]?.try &.each do |site|
          item = site.item
          case item.kind
          when .fun?
            sig = item.signature || next
            n = e.children.size
            next unless n == sig.params.size || (sig.variadic && n >= sig.params.size)
            # `out x` arguments: x is the pointee of the param's type.
            e.children.each_with_index do |c, i|
              ce = @body.expr(c)
              next unless ce.kind.other? && ce.syntax.out? && (tgt = ce.children[0]?)
              pt = sig.params[i]?.try(&.restriction).try { |r| @table[c_type(r, lib_id, site.file)] }
              elem = pt && pt.kind.named? && map[pt.def_id.not_nil!].full_name == "Pointer" ? pt.args[0]? : nil
              write_target(tgt, elem || @table.unknown)
            end
            record_c_target(e, site, lib_id, recv.not_nil!)
            ret = sig.return_type || return nil_t
            return ret == "Void" ? nil_t : c_type(ret, lib_id, site.file)
          when .c_var?
            record_c_target(e, site, lib_id, recv.not_nil!)
            return c_type(item.detail || next, lib_id, site.file)
          end
        end
        return nil
      end
      if r.kind.named?
        owner = r.def_id.not_nil!
        info = map[owner]
        return nil unless info.kind.c_struct? || info.kind.c_union?
        base = name.rchop('=')
        info.members[base]?.try &.each do |site|
          next unless site.item.kind.c_field?
          record_c_target(e, site, owner, recv.not_nil!)
          return c_type(site.item.detail || next, info.namespace || owner, site.file)
        end
      end
      nil
    end

    # A C call's declaration as its (unique) resolution.
    private def record_c_target(e : HIR::Expr, site : Semantics::Site, owner : Semantics::TypeId, self_t : TyId) : Nil
      m = MethodMatch.new(site, owner, Subst::EMPTY)
      n = e.children.size
      arg_params = Array(Int32?).new(n) { |i| i.as(Int32?) }
      c = CallCandidate.new(m, self_t, arg_params, Array(Int32?).new, Compatibility::Compatible)
      c.compat = Compatibility::Compatible
      @resolutions[e.id] = CallResolution.new(ResolutionKind::Unique, [c], [m], Coverage::Complete, UncertaintyReason::None)
    end

    # A type written inside a lib (`Point*`, `Size`, `Int32 -> Int32`).
    private def c_type(text : String, scope : Semantics::TypeId, file : FileId? = nil) : TyId
      TypeExprParser.parse(text, @table, scope, file: file)
    end

    # The def this body belongs to (for `previous_def` and `super`).
    property current_def : Semantics::Site? = nil

    # `previous_def` / `super` (with or without arguments): the def this
    # one redefines, or the same method in the nearest ancestor. Bare
    # forms pass the current def's own arguments.
    private def redef_call(e : HIR::Expr) : TyId?
      name = e.name || return nil
      return nil unless e.receiver.nil? && name.in?("previous_def", "super")
      cur = @current_def || return @table.unknown
      @summaries.try &.note_call_name(cur.item.name)
      owner = @ctx.ns
      sig = cur.item.signature
      class_side = !sig.try(&.receiver).nil?
      metaclass_self = @table[@ctx.self_type].kind.metaclass?
      key = class_side ? "self.#{cur.item.name}" : cur.item.name
      cands = if name == "previous_def"
                (map[owner].members[key]? || [] of Semantics::Site).select do |s|
                  s != cur && s.item.kind.def? && Infer.redefines?(cur, s)
                end.sort_by { |s| {s.file.value, s.item.range.start} }.last(1).map { |s| {s, owner_of(owner, s)} }
              else
                found = [] of {Semantics::Site, Semantics::TypeId}
                map.ancestors(owner).each do |anc|
                  next if anc == owner
                  if (ss = map[anc].members[key]?) && !(defs = ss.select(&.item.kind.def?)).empty?
                    found = defs.map { |s| {s, anc} }
                    break
                  end
                end
                if found.empty? && (class_side || metaclass_self)
                  recv_id = @table[self_for(@ctx.self_type)].def_id || owner
                  all = map.lookup_class_member(recv_id, cur.item.name).select(&.[0].item.kind.def?)
                  if idx = all.index { |(s, _)| s == cur }
                    found = all[(idx + 1)..]
                  elsif class_side
                    found = all.reject { |(_, o)| o == owner }
                  end
                end
                found
              end
      return @table.unknown if cands.empty?
      # Arguments: as written, or the current def's params when bare.
      site = e.text == "()" || !e.children.empty? || !e.named_args.empty? ? call_site(e) : bare_redef_site
      is_class = class_side || metaclass_self
      self_t = is_class ? self_for(@ctx.self_type) : @ctx.self_type
      st = @table[self_t]
      matches = cands.map do |(s, m_owner)|
        bindings = if st.kind.named?
                     is_class ? class_generic_bindings_for(st.def_id.not_nil!, st.args, m_owner) : generic_bindings_for(st.def_id.not_nil!, st.args, m_owner)
                   else
                     Subst::EMPTY
                   end
        MethodMatch.new(s, m_owner, bindings, class_method: is_class)
      end
      return_type_of(resolver.resolve([{self_t, matches}], site), e.block.try { |b| block_value(b) })
    end

    # Call site for a bare `super` / `previous_def`: the current def's
    # params, with their current types.
    private def bare_redef_site : CallSite
      args = [] of CallArg
      @body.bindings.each do |b|
        next unless b.kind.param?
        args << CallArg.new(@env[b.id]? || @table.unknown)
      end
      CallSite.new(args, [] of {String, CallArg}, false, false)
    end

    # Block argument types of `&.foo` blocks, set when entering them.
    @implicit_args = {} of HIR::ExprId => TyId

    # `xs.map(&.size)`: the receiver of `.size` is the block's argument.
    private def implicit_receiver(call : HIR::Expr) : TyId?
      return nil unless call.syntax.implicit_object_call? && call.receiver.nil?
      parent_id = @parent[call.id]? || return nil
      parent = @body.expr(parent_id)
      if parent.kind.when?
        # `case x; when .nil?`: the receiver is the subject.
        kase = @parent[parent_id]?.try { |k| @body.expr(k) } || return nil
        subj = kase.children[0]?
        return nil unless subj && !@body.expr(subj).kind.nop?
        return @types[subj]? || @table.unknown
      end
      # `&.a.b`: `a` is the receiver of `b`, both implicit_object_calls;
      # the block is above the outermost call of the chain.
      while parent.kind.call? && parent.syntax.implicit_object_call? && parent.receiver == call.id
        call = parent
        parent_id = @parent[call.id]? || return nil
        parent = @body.expr(parent_id)
      end
      # `&.a = v` / `&.a += v`: the assignment sits between the call (its
      # target) and the block.
      if (parent.kind.assign? || parent.kind.op_assign?) && parent.children[0]? == call.id
        parent_id = @parent[parent_id]? || return nil
        parent = @body.expr(parent_id)
      end
      return nil unless parent.syntax.implicit_object_call?
      @implicit_args[parent_id]? || @table.unknown
    end

    # Resolutions of calls, from the last evaluation of each call.
    getter resolutions = {} of HIR::ExprId => CallResolution

    # Union of the viable candidates' declared returns; unknown when any of
    # them has none or when coverage is proven Partial (an uncovered runtime
    # union member has no valid overload, so no proven return type exists).
    private def return_type_of(res : CallResolution, block_ret : TyId?) : TyId
      return @table.unknown if res.candidates.empty? || res.coverage.partial?
      results = res.candidates.map do |c|
        declared_return(c, block_ret) || return @table.unknown
      end
      union_or_unknown(results)
    end

    # -- macro-call expansion (issue #25, stage 2) -------------------------

    # A call resolving only to macros is typed by expanding it and typing
    # the expansion in the caller's scope. Nil when it does not apply
    # (mixed or non-macro candidates, no tree or expander, or a
    # declaration macro in a file-level type body — `getter`, `record`,
    # whose value is never used); failures answer unknown.
    private def expansion_call_type(e : HIR::Expr, res : CallResolution) : TyId?
      return nil if res.candidates.empty? || !res.candidates.all? { |c| c.match.site.item.kind.macro? }
      expander = @macro_expander || return nil
      tree = @tree || return nil
      ns = @type_body_ns.try(&.call(e.range.start)) || @ctx.ns
      return nil if @type_body_ns && ns != Semantics::DefMap::PROGRAM
      return @table.unknown unless node = expansion_call_node(tree, e.range)
      locals = expansion_locals(e)
      site = res.candidates.first.match.site
      scope = expansion_scope(e) || return nil
      text = expander.call(site, node, @file, locals.map(&.name).to_set, scope)
      text ? type_expansion(text, locals, ns, self_at(e)) : @table.unknown
    end

    # The macro's expansion scope (the compiler's `expansion_scope`): the
    # receiver's instance type for `Di[...]`/`IO::Error.from_errno`
    # calls, else the caller's self type. `@type` and path resolution in
    # the macro body see this, not the macro's owner or the caller ns.
    def expansion_scope(e : HIR::Expr) : TyId?
      if r = e.receiver
        t = type_of(r)
        # An unknown receiver gives no scope at all (unlike a
        # receiverless call, which gets the program).
        return nil if @table[t].kind.unknown?
      else
        t = self_at(e)
        # A top-level caller's scope is the program (compiler prints
        # `main` for `@type.name` there).
        t = @table.named(Semantics::DefMap::PROGRAM) if @table[t].kind.unknown?
      end
      @table[t].kind.metaclass? ? @table[t].args[0] : t
    end

    # Call-site locals visible at *e*. TypeDecl bindings a typed macro
    # argument declares inside the call (`bar Foo, a : Int32`) are not
    # caller locals.
    private def expansion_locals(e : HIR::Expr) : Array(HIR::Binding)
      @body.visible_bindings(e.range.start).reject do |b|
        b.kind.type_decl? && e.range.covers?(b.decl_range)
      end
    end

    # The call CST node for *e*: the innermost `call`, `index_call`, or
    # bare `identifier` whose range equals e's (all call exprs carry the
    # source node's range).
    private def expansion_call_node(tree : Syntax::Tree, range : TextRange) : Syntax::Node?
      node = tree.node_at(range.start, range.end)
      while n = node
        return nil unless n.range == range
        return n if n.kind.call? || n.kind.index_call? || n.kind.identifier?
        node = n.parent
      end
      nil
    end

    # Types *text* in the caller's scope: a synthetic
    # `def __expand(<live caller locals>) <text> end` is inferred with the
    # locals' current types as its params. Identifiers under nested defs
    # are not collected — a def cannot see the caller's locals. Cached and
    # recursion-cut through `Summaries#expansion` keyed on the text.
    private def type_expansion(text : String, locals : Array(HIR::Binding), ns : Semantics::TypeId, self_t : TyId) : TyId
      params = [] of String
      args = [] of TyId
      parse_ok = Syntax::Parser.with_tree(text) do |etree|
        next false if etree.has_error?
        live = {} of String => HIR::BindingId
        locals.each { |b| live[b.name] = b.id }
        etree.root.walk do |n|
          next false if n.kind.method_def? || n.kind.macro_def? || n.kind.fun_def?
          if n.kind.identifier? && (bid = live[n.text]?) && (t = @env[bid]?) && !params.includes?(n.text)
            params << n.text
            args << t
          end
          true
        end
        true
      end
      return @table.unknown unless parse_ok
      type_params = @ctx.type_params
      param_scope = @ctx.scope(@table)
      compute = -> {
        src = "def __expand(#{params.join(", ")})\n#{text}\nend\n"
        Syntax::Parser.with_tree(src) do |dtree|
          next nil.as(Summaries::Summary?) if dtree.has_error?
          def_node = dtree.root.named_children.first?
          next nil.as(Summaries::Summary?) unless def_node && def_node.kind.method_def?
          body = HIR::LowerBody.lower(def_node)
          # `return`/`yield` would bind to the synthetic def, not the caller's.
          next nil.as(Summaries::Summary?) if body.exprs.any? { |x| x.kind.return? || x.kind.yield? }
          inner = Infer.new(body, DefContext.new(ns, self_t, type_params, param_scope), @table)
          inner.source_loader = @source_loader
          inner.summaries = @summaries
          inner.summary_depth = summary_depth
          inner.summarising = true
          inner.param_args = args
          inner.macro_expander = @macro_expander
          inner.def_body_expander = @def_body_expander
          inner.file = @file
          inner.with_tree(dtree)
          inner.run
          Summaries::Summary.new(inner.opaque_macros? ? @table.unknown : inner.return_type, [] of TyId).as(Summaries::Summary?)
        end
      }
      result = if cache = @summaries
                 file_id = @file.try(&.value.to_i32) || -1
                 cache.expansion(text.hash, ns.value, self_t, args, file_id) { compute.call }.returns
               else
                 compute.call.try(&.returns) || @table.unknown
               end
      # A cut expansion cycle is not a return path.
      result == @table.pending ? @table.unknown : result
    end

    private def block_args(blk : HIR::Expr) : Array(HIR::BindingId)
      # The block expression lives in its own scope (see LowerBody#lower_block).
      return HIR::Body::EMPTY_BINDINGS unless own_scope?(blk)
      @body.block_args(blk.scope)
    end

    @resolver : CallResolver? = nil

    def resolver : CallResolver
      @resolver ||= begin
        r = CallResolver.new(@table)
        r.yields = ->(s : Semantics::Site) { @source_loader ? yields?(s) : false }
        if s = @summaries
          r.on_combo_truncation = -> { s.note_combo_truncation }
        end
        r
      end
    end

    # Overload resolution of a call expression with the argument types
    # inferred for it (operand types from the call's last evaluation).
    def resolve_call(call : HIR::Expr) : CallResolution
      name = call.name || return CallResolution.unresolved
      if s = @summaries
        s.note_call_name(name)
        s.note_call_name("initialize") if name == "new"
      end
      site = call_site(call)
      if call.global?
        top = top_level_sites(name)
        groups = top.empty? ? [] of {TyId, Array(MethodMatch)} : [{@table.unknown, top}]
        decl_inc = map.declarations_incomplete?(Semantics::DefMap::PROGRAM)
        return resolver.resolve(groups, site, declarations_incomplete: decl_inc)
      end
      recv_t = call.receiver.try { |r| operand(r) } || implicit_receiver(call)
      receiver = recv_t || implicit_self(call)
      receiver_unknown = @table.unknown?(receiver) && !(recv_t.nil? && @ctx.ns == Semantics::DefMap::PROGRAM)
      groups, uncovered_receivers, decl_inc = receiver_dispatch_info(receiver, name, allow_private_macro: call.receiver.nil?)
      # When `self` was narrowed to an interface module via `self.is_a?(Mod)`
      # with no concrete subclass intersection, preserve methods declared on
      # `@ctx.self_type` when `Mod` itself does not declare *name*.
      if groups.empty? && @env.has_key?(SELF_BINDING) &&
         (call.receiver.nil? || call.receiver.try { |r| @body.expr(r).kind.self? }) &&
         receiver != @ctx.self_type && !@table.unknown?(@ctx.self_type)
        base_groups, base_uncov, base_inc = receiver_dispatch_info(@ctx.self_type, name, allow_private_macro: call.receiver.nil?)
        unless base_groups.empty?
          groups = base_groups
          uncovered_receivers = base_uncov
          decl_inc ||= base_inc
        end
      end
      if groups.empty? && recv_t.nil?
        top = top_level_sites(name)
        unless top.empty?
          groups = [{@table.unknown, top}]
          uncovered_receivers = 0
          receiver_unknown = false
          decl_inc ||= map.declarations_incomplete?(Semantics::DefMap::PROGRAM)
        else
          decl_inc ||= map.declarations_incomplete?(Semantics::DefMap::PROGRAM)
        end
      end
      res = resolver.resolve(
        groups,
        site,
        receiver_unknown: receiver_unknown,
        uncovered_receivers: uncovered_receivers,
        declarations_incomplete: decl_inc,
      )
      recv_t ? forwarded(res, recv_t, name, site) : res
    end

    FORWARD_DEPTH = 3

    # `forward_missing_to target`: when no overload of the receiver's
    # type fits, the compiler repeats the call on the target (even if the
    # name exists: `W#size(Int32)` doesn't stop `w.size`). Followed
    # through up to FORWARD_DEPTH wrappers. A hand-written
    # `macro method_missing` is not followed (it needs macro evaluation).
    private def forwarded(res : CallResolution, recv : TyId, name : String, site : CallSite) : CallResolution
      FORWARD_DEPTH.times do
        return res unless res.candidates.empty?
        recv = forward_target(recv) || return res
        groups, uncovered, decl_inc = receiver_dispatch_info(recv, name, allow_private_macro: false)
        fwd = resolver.resolve(
          groups,
          site,
          receiver_unknown: @table.unknown?(recv),
          uncovered_receivers: uncovered,
          declarations_incomplete: decl_inc,
        )
        res = fwd unless fwd.candidates.empty? && fwd.family.empty?
      end
      res
    end

    # Type of the `forward_missing_to` target of *recv* (a named type),
    # with the receiver's generic arguments: an ivar, or a method with
    # no arguments (`inner`, `self.instance`).
    def forward_target(recv : TyId) : TyId?
      t = @table[recv]
      return nil unless t.kind.named?
      def_id = t.def_id.not_nil!
      mm = map.lookup_member(def_id, "method_missing").find(&.item.kind.macro?) || return nil
      return nil unless mm.item.origin.macro?
      target = mm.item.detail || return nil
      ty = if target.matches?(/\A@\w+\z/)
             Subst.apply(@table, lookup_ivar_type(def_id, target, false), generic_bindings(def_id, t.args))
           elsif m = target.match(/\A(?:self\.)?([a-z_]\w*[?!]?)\z/)
             call_return(recv, m[1], [] of TyId, nil)
           end
      ty unless ty.nil? || @table.unknown?(ty) || ty == recv
    end

    # Call shape with argument types from this inference.
    def call_site(call : HIR::Expr) : CallSite
      args = [] of CallArg
      dsplat = false
      named = [] of {String, CallArg}
      call.children.each do |c|
        a = @body.expr(c)
        case a.kind
        when .splat?
          # `*tuple`: its elements are the arguments; other splats hide
          # the count.
          st = a.children[0]?.try { |x| @table[operand(x)] }
          if st && st.kind.tuple?
            st.args.each { |t| args << CallArg.new(t) }
          else
            args << CallArg.new(@table.unknown, splat: true)
          end
        when .double_splat?
          st = a.children[0]?.try { |x| @table[operand(x)] }
          if st && st.kind.named_tuple?
            st.names.each_with_index { |n, i| named << {n, CallArg.new(st.args[i])} }
          else
            dsplat = true
          end
        else
          args << CallArg.new(operand(c), literal: a.kind.literal? ? a.syntax : nil)
        end
      end
      call.named_args.each do |(n, v)|
        a = @body.expr(v)
        named << {n, CallArg.new(operand(v), literal: a.kind.literal? ? a.syntax : nil)}
      end
      # `x.name = v` / `x.name += v`: the setter's argument is the value
      # (`x.name=(v)`). Operator assignments pass the operation's result,
      # unknown while the target itself is being evaluated.
      if (setter = setter_value(call))
        args << setter
      end
      CallSite.new(args, named, dsplat, !call.block.nil?)
    end

    private def setter_value(call : HIR::Expr) : CallArg?
      parent = @parent[call.id]? || return nil
      arg = @body.setter_argument(call, parent) || return nil
      v = arg[0] || return CallArg.new(@table.unknown)
      a = @body.expr(v)
      CallArg.new(@types[v]? || @table.unknown, literal: a.kind.literal? ? a.syntax : nil)
    end

    # Methods named *name* per receiver member type: instance methods for
    # instance types, `self.` methods (and `extend`ed modules) for
    # metaclasses. Unknown receivers have no groups.
    def method_groups(receiver_type : TyId, name : String, allow_private_macro : Bool = true) : Array({TyId, Array(MethodMatch)})
      if s = @summaries
        s.note_call_name(name)
        s.note_call_name("initialize") if name == "new"
      end
      without_redefined(method_groups_all(receiver_type, name, allow_private_macro))
    end

    # Drops defs that a later def with the same restrictions redefines in
    # the same type (reopened classes, `previous_def` chains): the
    # compiler keeps only the last one.
    private def without_redefined(groups : Array({TyId, Array(MethodMatch)})) : Array({TyId, Array(MethodMatch)})
      return groups if groups.all? { |(_, ms)| ms.size <= 1 }
      groups.map do |(self_t, ms)|
        next {self_t, ms} if ms.size <= 1
        kept = ms.reject do |m|
          ms.any? { |o| o != m && o.owner == m.owner && Infer.redefines?(o.site, m.site) }
        end
        {self_t, kept}
      end
    end

    # Does *later* redefine *earlier* (same owner type checked by caller)?
    # Mirrors Crystal's `DefWithMetadata#old_restriction_of?` mutual equality
    # (`compiler/crystal/semantic/restrictions.cr:375-505`): same receiver/block/
    # splat/double-splat/required-named shape, overlapping positional counts,
    # and matching restrictions across every corresponding positional parameter
    # (including defaulted ones, so `setup(level : Severity = ...)` and
    # `setup(sources : String = ..., level : Severity = ...)` stay distinct).
    def self.redefines?(later : Semantics::Site, earlier : Semantics::Site) : Bool
      return false unless later.item.name == earlier.item.name && later.item.kind == earlier.item.kind
      return false unless Infer.declared_after?(later, earlier)
      ls = later.item.signature || return false
      es = earlier.item.signature || return false
      return false unless (ls.receiver.nil?) == (es.receiver.nil?)
      redefines_signature?(ls, es)
    end

    def self.redefines_signature?(a : Items::Signature, b : Items::Signature) : Bool
      return false unless a.params.any?(&.kind.block?) == b.params.any?(&.kind.block?)

      sa = a.params.index(&.kind.splat?)
      sb = b.params.index(&.kind.splat?)
      return false unless sa == sb
      if sa && sb
        ap = a.params[sa]
        bp = b.params[sb]
        return false unless ap.name.nil? == bp.name.nil? && ap.restriction == bp.restriction
      end

      da = a.params.find(&.kind.double_splat?)
      db = b.params.find(&.kind.double_splat?)
      return false unless da.nil? == db.nil?
      return false if da && db && da.restriction != db.restriction

      na = required_named_key(a, sa)
      nb = required_named_key(b, sb)
      return false unless na == nb

      pa = pre_splat_params(a, sa)
      pb = pre_splat_params(b, sb)
      min_a = pa.index { |p| !p.default.nil? } || pa.size
      min_b = pb.index { |p| !p.default.nil? } || pb.size
      max_a = pa.size
      max_b = pb.size
      return false if min_a > max_b || min_b > max_a

      named_splat = !!(sa && !a.params[sa].name.nil?)
      check_len = named_splat ? Math.min(min_a, min_b) : Math.min(max_a, max_b)
      check_len.times do |i|
        return false unless pa[i].restriction == pb[i].restriction
      end
      true
    end

    private def self.pre_splat_params(sig : Items::Signature, splat_idx : Int32?) : Array(Items::Param)
      limit = splat_idx || sig.params.size
      res = [] of Items::Param
      limit.times do |i|
        p = sig.params[i]
        res << p if p.kind.positional?
      end
      res
    end

    private def self.required_named_key(sig : Items::Signature, splat_idx : Int32?) : Array({String?, String?})
      return [] of {String?, String?} unless splat_idx
      res = [] of {String?, String?}
      ((splat_idx + 1)...sig.params.size).each do |i|
        p = sig.params[i]
        res << {p.call_name, p.restriction} if p.kind.positional? && p.default.nil?
      end
      res.sort_by! { |(name, _)| name || "" }
    end

    # Key for completion's ancestor-shadowing filter: all pre-splat positional
    # restrictions (including defaulted params so distinct defaulted overloads
    # like `Log.setup` do not shadow one another), plus splat/double-splat/block
    # shape and required named params.
    def self.redef_key(sig : Items::Signature) : Array(String)
      key = [] of String
      splat = sig.params.index(&.kind.splat?)
      sig.params.each_with_index do |p, i|
        case p.kind
        in .positional?
          if splat && i > splat
            key << "named:#{p.call_name}:#{p.restriction}" if p.default.nil?
          else
            key << "pos:#{p.restriction}"
          end
        in .splat?        then key << "*#{p.name ? "" : "marker"}:#{p.restriction}"
        in .double_splat? then key << "**"
        in .block?        then key << "&"
        end
      end
      key
    end

    # Source order within a file; across files the DefMap's file order
    # (which follows the require closure only approximately).
    def self.declared_after?(a : Semantics::Site, b : Semantics::Site) : Bool
      a.file == b.file ? a.item.range.start > b.item.range.start : a.file.value > b.file.value
    end

    # Methods named *name* per receiver member type, together with the count
    # of receiver union members that had zero candidate methods and whether any
    # receiver member (or its ancestors/extends) had incomplete declaration
    # expansion in `DefMap`.
    #
    # Static call resolution keeps virtual receivers (`Parent+`, `Shape+`) on
    # their declared contract so navigation, references, and call hierarchy
    # target `Parent#m` / `Shape#m` and never leak subclass-only methods onto a
    # base receiver. Runtime return and block specialization passes
    # `expand_virtual: true` via `#runtime_dispatch_resolution`.
    private def receiver_dispatch_info(
      receiver_type : TyId,
      name : String,
      allow_private_macro : Bool = true,
      *,
      expand_virtual : Bool = false,
    ) : {Array({TyId, Array(MethodMatch)}), Int32, Bool}
      if s = @summaries
        s.note_call_name(name)
        s.note_call_name("initialize") if name == "new"
      end
      groups = [] of {TyId, Array(MethodMatch)}
      uncovered = 0
      decl_incomplete = map.stats.any_capped?
      @table.each_member(receiver_type) do |member|
        t = @table[member]
        next if t.kind.unknown? || t.kind.pending? || t.kind.no_return?
        targets = expand_virtual ? runtime_receivers(member, name) : [member]
        decl_incomplete = true unless targets
        (targets || [member]).each do |target|
          tt = @table[target]
          decl_incomplete ||= member_declarations_incomplete?(tt)
          before = groups.size
          capped = append_member_groups(groups, target, tt, name, allow_private_macro)
          decl_incomplete ||= capped
          uncovered += 1 if groups.size == before && !capped && !tt.kind.type_param?
        end
      end
      {without_redefined(groups), uncovered, decl_incomplete}
    end

    private def virtual_dispatch_needed?(res : CallResolution) : Bool
      res.candidates.any? do |c|
        @table[c.self_type].virtual &&
          (c.match.site.item.signature.try(&.is_abstract) || overridden_below?(c))
      end
    end

    private def runtime_dispatch_resolution(
      call : HIR::Expr,
      receiver_type : TyId,
      name : String,
      static_res : CallResolution,
    ) : CallResolution
      return static_res if call.global? || !virtual_dispatch_needed?(static_res)
      groups, uncovered, decl_inc = receiver_dispatch_info(
        receiver_type,
        name,
        allow_private_macro: call.receiver.nil?,
        expand_virtual: true,
      )
      return static_res if groups.empty?
      resolver.resolve(
        groups,
        call_site(call),
        receiver_unknown: @table.unknown?(receiver_type),
        uncovered_receivers: uncovered,
        declarations_incomplete: decl_inc,
      )
    end

    # Bound traversal itself, including abstract nodes. Never dispatch
    # just a prefix of the hierarchy. A nil result retains the declaration
    # for navigation but prevents a claim of complete coverage.
    private def runtime_receivers(member : TyId, name : String) : Array(TyId)?
      t = @table[member]
      meta = t.kind.metaclass?
      t = @table[t.args.first] if meta
      return [member] unless t.virtual
      root = t.def_id.not_nil!
      # Abstract roots without this declaration use the existing
      # implementation search. Its candidates are useful for navigation
      # even when a standalone body lacks call-site restrictions.
      return nil if !meta && map.abstract?(root) && map.lookup_member(root, name).empty?
      queue = [root]
      targets = [] of TyId
      queue.each do |d|
        map.subtypes(d).each do |child|
          next if queue.includes?(child)
          return nil if queue.size > MAX_VIRTUAL
          queue << child
        end
        next if map.abstract?(d)
        args = t.args
        if d != root
          params = @table.owner_type_params(d)
          inherited = @table.generic_bindings_for(d, params, root)
          bound = {} of TyId => TyId
          @table.owner_type_params(root).each_with_index do |p, i|
            actual = args[i]? || return nil
            pattern = inherited[p]? || return nil
            Subst.unify(@table, pattern, actual, bound)
          end
          args = params.map { |p| bound[p]? || return nil }
          next unless @table.owner_type_params(root).each_with_index.all? { |p, i| Subst.apply(@table, inherited[p], bound) == t.args[i] }
        end
        exact = @table.named(d, args)
        targets << (meta ? @table.metaclass(exact) : exact)
      end
      targets.empty? ? nil : targets
    end

    private def member_declarations_incomplete?(t : Ty) : Bool
      return true if map.stats.any_capped?
      return false if map.incomplete_types.empty?
      case t.kind
      when .named?
        id = t.def_id
        id ? map.declarations_incomplete?(id) : false
      when .metaclass?
        inner = @table[t.args[0]]
        id = inner.kind.named? ? inner.def_id : nil
        id ? map.declarations_incomplete?(id, class_side: true) : false
      else
        id = Types.structural_def(map, t)
        id ? map.declarations_incomplete?(id) : false
      end
    end

    private def method_groups_all(receiver_type : TyId, name : String, allow_private_macro : Bool = true) : Array({TyId, Array(MethodMatch)})
      groups = [] of {TyId, Array(MethodMatch)}
      @table.each_member(receiver_type) do |member|
        append_member_groups(groups, member, @table[member], name, allow_private_macro)
      end
      groups
    end

    # Appends method match group(s) for one concrete receiver member *member*
    # (`t = @table[member]`). Returns `true` only when an abstract receiver hit
    # `MAX_VIRTUAL` so callers know coverage is capped rather than uncovered.
    private def append_member_groups(
      groups : Array({TyId, Array(MethodMatch)}),
      member : TyId,
      t : Ty,
      name : String,
      allow_private_macro : Bool,
    ) : Bool
      ms = [] of MethodMatch
      case t.kind
      when .named?
        def_id = t.def_id.not_nil!
        map.lookup_member(def_id, name).each do |site|
          next unless site.item.kind.def? || site.item.kind.macro?
          next unless member_macro_visible?(site, allow_private_macro)
          owner = owner_of(def_id, site)
          ms << MethodMatch.new(site, owner, generic_bindings_for(def_id, t.args, owner))
        end
        # A call on an abstract class with no matching member dispatches
        # to every concrete descendant that defines it (the compiler
        # rejects a program where one lacks it; those are skipped).
        if ms.empty? && map.abstract?(def_id)
          impls = [] of {TyId, Array(MethodMatch)}
          too_many = false
          map.descendants(def_id).each do |d|
            next if map.abstract?(d)
            sites = map.lookup_member(d, name).select do |s|
              (s.item.kind.def? || s.item.kind.macro?) && member_macro_visible?(s, allow_private_macro) && !s.item.signature.try(&.is_abstract)
            end
            next if sites.empty?
            sub = @table.named(d, @table.owner_type_params(d))
            impls << {sub, sites.map { |s| owner = owner_of(d, s); MethodMatch.new(s, owner, generic_bindings_for(d, [] of TyId, owner)) }}
            if impls.size > MAX_VIRTUAL
              too_many = true
              break
            end
          end
          impls.each { |g| groups << g } unless too_many
          return too_many
        end
      when .tuple?, .named_tuple?, .proc?
        # Structural types resolve through their nominal type
        # (`{Int32}` → `Tuple`). Splat type params cannot be bound
        # positionally, so own params stay unknown — except `Proc`'s
        # `R` (the proc's return type) and `Tuple`'s `T` (the element
        # union used by `Union(*T)` and `Indexable(Union(*T))`).
        def_id = Types.structural_def(map, t) || return false
        elem_u = t.kind.tuple? && !t.args.empty? ? union_or_unknown(t.args) : nil
        proc_r = t.kind.proc? && !t.args.empty? ? t.args.last : nil
        map.lookup_member(def_id, name).each do |site|
          next unless site.item.kind.def? || site.item.kind.macro?
          next unless member_macro_visible?(site, allow_private_macro)
          owner = owner_of(def_id, site)
          bindings = generic_bindings_for(def_id, EMPTY_ARGS, owner)
          if proc_r && owner == def_id
            bindings = bindings.dup
            bindings[@table.type_param("R", def_id)] = proc_r
          elsif elem_u
            bindings = bindings.dup
            bindings[@table.type_param("T", def_id)] = elem_u if owner == def_id
            map.ancestors(owner).each do |anc|
              map[anc].type_params.each do |p|
                bindings[@table.type_param(p, anc)] = elem_u if p == "T"
              end
            end
          end
          ms << MethodMatch.new(site, owner, bindings)
        end
      when .type_param?
        if obj = map.lookup_path("::Object")
          map.lookup_member(obj, name).each do |site|
            next unless site.item.kind.def? || site.item.kind.macro?
            next unless member_macro_visible?(site, allow_private_macro)
            ms << MethodMatch.new(site, owner_of(obj, site), Subst::EMPTY)
          end
        end
      when .metaclass?
        inst = @table[t.args[0]]
        if inst.kind.named?
          def_id = inst.def_id.not_nil!
          if name == "new"
            # Hand-written and generated (`initialize`) constructors.
            Constructors.of(map, def_id).each do |ctor|
              ms << MethodMatch.new(ctor.site || next, ctor.owner, generic_bindings_for(def_id, inst.args, ctor.owner),
                class_method: !ctor.generated?)
            end
            map.superclass_chain(def_id).each do |tid|
              map.extends(tid).reverse_each do |ext|
                map.ancestors(ext).each do |anc|
                  map[anc].members["new"]?.try &.each do |site|
                    next unless site.item.kind.def? || site.item.kind.macro?
                    next unless member_macro_visible?(site, allow_private_macro)
                    ms << MethodMatch.new(site, anc, class_generic_bindings_for(def_id, inst.args, anc),
                      class_method: true)
                  end
                end
              end
            end
          else
            class_members = map.lookup_class_member(def_id, name)
            class_members.each do |(site, owner)|
              next unless site.item.kind.def? || site.item.kind.macro?
              next unless member_macro_visible?(site, allow_private_macro)
              ms << MethodMatch.new(site, owner, class_generic_bindings_for(def_id, inst.args, owner),
                class_method: true)
            end
            # Macros are metaclass members in the compiler (`Type#lookup_macro`
            # walks the instance parents); here they are instance members, so a
            # type-body call (`namespace :dian`) only finds them this way. That
            # walk stops at a type that defines the method: the nearer level
            # wins and a macro wins at its own level. `self.` defs count;
            # extended modules are not on that path.
            macros = macro_sites(def_id, name, allow_private_macro).map do |site, owner|
              MethodMatch.new(site, owner, generic_bindings_for(def_id, inst.args, owner))
            end
            unless macros.empty?
              ancestors = map.ancestors(def_id)
              level = ->(owner : Semantics::TypeId) { ancestors.index(owner) || ancestors.size }
              macro_level = macros.min_of { |m| level.call(m.owner) }
              def_level = class_members.select { |(s, _)| s.item.kind.def? }
                .compact_map { |(_, o)| ancestors.index(o) }
                .min?
              if def_level.nil? || macro_level <= def_level
                ms = macros
              end
            end
          end
        elsif !inst.kind.type_param?
          return false
        end
        # A type is also a `Class` instance (`Foo.name`, `Foo.class`, `T.name`, `T.class`).
        if ms.empty? && (cls = map.lookup_path("::Class"))
          map.lookup_member(cls, name).each do |site|
            next unless site.item.kind.def? || site.item.kind.macro?
            next unless member_macro_visible?(site, allow_private_macro)
            ms << MethodMatch.new(site, owner_of(cls, site), Subst::EMPTY)
          end
          unless ms.empty?
            groups << {member, ms}
            return false
          end
        end
      end
      groups << {self_for(member), ms} unless ms.empty?
      false
    end

    # A `private macro` on a type is callable without an explicit receiver
    # (including from reopened definitions in other files), but not with an
    # explicit receiver (`Foo.priv_macro`).
    private def member_macro_visible?(site : Semantics::Site, allow_private_macro : Bool) : Bool
      allow_private_macro || !(site.item.kind.macro? && site.item.visibility.private?)
    end

    # The macros named *name* visible from a type body or a type receiver:
    # the instance ancestors' macros, then `Object`'s for a module (the
    # compiler's `Type#lookup_macro` and `Call#in_macro_target`). Only
    # macros: instance defs are not callable there.
    private def macro_sites(def_id : Semantics::TypeId, name : String, allow_private_macro : Bool = true) : Array({Semantics::Site, Semantics::TypeId})
      result = [] of {Semantics::Site, Semantics::TypeId}
      map.lookup_member(def_id, name).each do |site|
        next unless site.item.kind.macro? && member_macro_visible?(site, allow_private_macro)
        owner = owner_of(def_id, site)
        result << {site, owner} unless result.any? { |(s, _)| s == site }
      end
      if map[def_id].kind.module? && (obj = map.lookup_path("::Object"))
        map.lookup_member(obj, name).each do |site|
          next unless site.item.kind.macro? && member_macro_visible?(site, allow_private_macro)
          owner = owner_of(obj, site)
          result << {site, owner} unless result.any? { |(s, _)| s == site }
        end
      end
      result
    end

    # Top-level defs and macros named *name*, then those of modules
    # included at the top level (`include Spec::Methods` gives `describe`,
    # `it`), nearest first: the program's own defs, then the last include.
    # Instance methods only (a module's `def self.x` is not included).
    # Top-level `private def` and `private macro` are file-private: in Crystal
    # file-private defs shadow public PROGRAM defs, while public PROGRAM macros
    # take precedence over file-private macros.
    def top_level_sites(name : String) : Array(MethodMatch)
      result = [] of MethodMatch
      map.ancestors(Semantics::DefMap::PROGRAM).each do |anc|
        sites = map[anc].members[name]? || next
        if anc == Semantics::DefMap::PROGRAM
          if file = @file
            priv_defs = [] of MethodMatch
            pub_defs = [] of MethodMatch
            pub_macros = [] of MethodMatch
            priv_macros = [] of MethodMatch
            sites.each do |s|
              if s.item.kind.def?
                if s.item.visibility.private?
                  priv_defs << MethodMatch.new(s, anc, Subst::EMPTY) if s.file == file
                else
                  pub_defs << MethodMatch.new(s, anc, Subst::EMPTY)
                end
              elsif s.item.kind.macro?
                if s.item.visibility.private?
                  priv_macros << MethodMatch.new(s, anc, Subst::EMPTY) if s.file == file
                else
                  pub_macros << MethodMatch.new(s, anc, Subst::EMPTY)
                end
              end
            end
            result.concat(priv_defs.empty? ? pub_defs : priv_defs)
            result.concat(pub_macros.empty? ? priv_macros : pub_macros)
          else
            sites.each do |s|
              next unless s.item.kind.def? || s.item.kind.macro?
              result << MethodMatch.new(s, anc, Subst::EMPTY)
            end
          end
        else
          sites.each do |s|
            next unless s.item.kind.def? || s.item.kind.macro?
            result << MethodMatch.new(s, anc, Subst::EMPTY)
          end
        end
        # Nearer declarations shadow included ones of the same name.
        break unless result.empty?
      end
      result
    end

    # The ancestor that declares *site* (for parsing its types).
    private def owner_of(start : Semantics::TypeId, site : Semantics::Site) : Semantics::TypeId
      map.ancestors(start).find { |a| map[a].sites.any? { |s| s.file == site.file && s.item.range.covers?(site.item.range) } } || start
    end

    # Generic params of *def_id* bound to *args* (`Array(T)` + `[String]`
    # → T = String), plus bindings inherited through generic superclasses
    # and includes such as `Indexable(T)`.
    private def generic_bindings(def_id : Semantics::TypeId, args : Array(TyId)) : Hash(TyId, TyId)
      @table.generic_bindings(def_id, args)
    end

    private def generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(TyId, TyId)
      @table.generic_bindings_for(def_id, args, ancestor)
    end

    private def class_generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(TyId, TyId)
      @table.class_generic_bindings_for(def_id, args, ancestor)
    end

    # Block arg types from `& : T, U -> R` / `&block : T -> R` restrictions,
    # else from the `yield`s in the method body (shallow summary).
    private def block_types_for(cands : Array(CallCandidate), block_ret : TyId? = nil) : Array(TyId)
      cands.each do |c|
        m = c.match
        sig = m.site.item.signature || next
        bp = sig.params.find(&.kind.block?)
        r = bp.try(&.restriction)
        unless r
          ts = yield_summary(m, c.self_type, c, block_ret)
          return ts unless ts.empty?
          next
        end
        def_scope = m.site.item.object_id
        tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings, def_scope)
        t = TypeExprParser.parse(r, @table, m.owner, tparams, c.self_type, file: m.site.file)
        pt = @table[t]
        next unless pt.kind.proc?
        # Unbound `forall` vars stay open (`U` of `each_with_object` without
        # an argument type); the owner's own params (`T` inside Array) are
        # meaningful there.
        bindings = arg_bindings(c)
        return pt.args[0...-1].map do |a|
          x = Subst.apply(@table, a, bindings)
          # Only this callee's own unbound `forall` vars become unknown;
          # caller TypeParams (which have a different owner/def_scope) stay intact.
          sig.free_vars.any? { |fv| mentions_param?(x, @table.type_param(fv, nil, def_scope)) } ? @table.unknown : x
        end
      end
      [] of TyId
    end

    private def mentions_param?(t : TyId, target : TyId) : Bool
      return true if t == target
      @table[t].args.any? { |x| mentions_param?(x, target) }
    end

    # Receiver bindings plus `forall` vars bound from the restrictions of
    # the parameters the arguments went to. For a class method of a bare
    # generic (`#open_owner_params`) the owner's params are bound the same
    # way; those still unbound stay open with *keep_open* (the block's
    # value may bind them), else unknown as in the receiver.
    private def arg_bindings(c : CallCandidate, keep_open = false) : Hash(TyId, TyId)
      m = c.match
      bindings = m.bindings.dup
      sig = m.site.item.signature || return bindings
      open = open_owner_params(c)
      return bindings if sig.free_vars.empty? && open.nil?
      open.try &.each { |p| bindings.delete(@table.type_param(p, m.owner)) }
      def_scope = m.site.item.object_id
      tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings, def_scope)
      (c.arg_params + c.named_params).each_with_index do |pi, i|
        next unless pi && (r = sig.params[pi].restriction) && (a = c.effective_arg_type(i))
        next if sig.params[pi].kind.double_splat?
        pattern = TypeExprParser.parse(r, @table, m.owner, tparams, c.self_type, file: m.site.file)
        Subst.unify(@table, pattern, as_ancestor(a, pattern), bindings)
      end
      close_owner_params(c, bindings) unless keep_open
      bindings
    end

    # Open owner params left unbound become unknown; all of them when an
    # argument has no type: other overloads may fit too, and one binding
    # T from the wrong argument would be a wrong answer (`Slice.new(msg,
    # n)` with an unknown `msg` also fits `new(size, value : T)`).
    private def close_owner_params(c : CallCandidate, bindings : Hash(TyId, TyId)) : Nil
      open = open_owner_params(c) || return
      ambiguous = c.matched_arg_types.any? { |t| @table.unknown?(t) }
      open.each do |p|
        tp = @table.type_param(p, c.match.owner)
        bindings[tp] = @table.unknown if ambiguous || !bindings.has_key?(tp)
      end
    end

    # Owner params of a class method called on a bare generic
    # (`Array.new(3) { "x" }`, `Pointer.malloc(3, 1)`; not
    # `Array(String).new`): the receiver leaves them unknown, the
    # arguments and the block's value bind them. Only for a def of the
    # receiver's own type.
    private def open_owner_params(c : CallCandidate) : Array(String)?
      sig = c.match.site.item.signature || return nil
      return nil unless sig.receiver || c.match.class_method
      st = @table[c.self_type]
      return nil unless st.kind.named? && st.args.empty? && st.def_id == c.match.owner
      params = map[c.match.owner].type_params
      params.empty? ? nil : params
    end

    # *actual* seen as the generic ancestor that *pattern* names, so that
    # `Indexable(T)` binds T from an `Array(Int32)` (`include
    # Indexable(T)`). Unchanged when that isn't an ancestor.
    private def as_ancestor(actual : TyId, pattern : TyId) : TyId
      a, p = @table[actual], @table[pattern]
      if a.kind.metaclass? && p.kind.metaclass?
        inner = as_ancestor(a.args[0], p.args[0])
        return inner == a.args[0] ? actual : @table.metaclass(inner)
      end
      return actual unless a.kind.named? && p.kind.named?
      aid = a.def_id.not_nil!
      pid = p.def_id.not_nil!
      if aid == pid
        return actual unless a.args.size == p.args.size && !a.args.empty?
        mapped = a.args.zip(p.args).map { |x, y| as_ancestor(x, y) }
        return mapped == a.args ? actual : @table.named(aid, mapped)
      end
      return actual unless map.ancestors(aid).includes?(pid)
      gb = generic_bindings_for(aid, a.args, pid)
      @table.named(pid, map[pid].type_params.map { |tp| gb[@table.type_param(tp, pid)]? || @table.unknown })
    end

    # `self` of an open-owner call with *bindings* (`#free_var_bindings`)
    # applied; nil while a param is unknown.
    private def bound_self(c : CallCandidate, bindings : Hash(TyId, TyId)) : TyId?
      params = open_owner_params(c) || return nil
      args = params.map { |p| bindings[@table.type_param(p, c.match.owner)]?.try { |t| @table.unknown?(t) ? nil : t } || return nil }
      @table.named(c.match.owner, args)
    end

    # Return type of one candidate, with generic and `forall` substitution.
    private def declared_return(c : CallCandidate, block_ret : TyId?) : TyId?
      m = c.match
      item = m.site.item
      sig = item.signature || return nil
      owner = map[m.owner]
      self_t = c.self_type
      text = sig.return_type
      # A capped hierarchy may still inherit a single body. An override
      # without a shared contract cannot establish a result for all targets.
      if @table[self_t].virtual && text.nil? && (sig.is_abstract || overridden_below?(c))
        return nil
      end
      if text.nil? && sig.is_abstract
        # An abstract def without a return type returns what its
        # implementations in concrete subtypes do.
        return virtual_return(c, block_ret)
      end
      # The `new` generated from an `initialize` (a union of metaclasses
      # as the receiver: `klass.new(...)`): the instance.
      return self_t if item.name == "initialize" && sig.receiver.nil?
      if text.nil?
        # `getter x = [] of T` (directly in source or emitted by a user macro
        # such as Lucky's `needs`): look up the backing ivar on the concrete
        # receiver first (so abstract base-class accessors find subclass ivars),
        # falling back to `m.owner`.
        if item.builtin_macro_item? && sig.params.empty? && item.name[0].letter?
          class_var = !sig.receiver.nil?
          ivar = (class_var ? "@@" : "@") + item.name.rstrip("?!")
          st = @table[self_t]
          recv_id = st.kind.named? ? st.def_id : nil
          t = @table.unknown
          bindings = m.bindings
          if recv_id && recv_id != m.owner
            sub = lookup_ivar_type(recv_id, ivar, class_var)
            unless @table.unknown?(sub)
              t = sub
              bindings = generic_bindings(recv_id, st.args)
            end
          end
          t = lookup_ivar_type(m.owner, ivar, class_var) if @table.unknown?(t)
          return Subst.apply(@table, t, bindings) unless @table.unknown?(t)
        end
        # `def self.new` returns what its body does (`"custom"`). Bodies
        # that end in `new(...)` / `allocate` (the stdlib's) summarise as
        # the owner's instance, often with generic args left open: those
        # take `self` with the args bound from the call.
        if item.name == "new" && !primitive_name(item)
          t = summary(c, block_ret).returns
          unless t == @table.pending || @table.unknown?(t) || @table[self_for(t)].def_id == @table[self_t].def_id
            r = Subst.apply(@table, t, free_var_bindings(c, block_ret))
            return r unless still_open?(r, c)
          end
          return bound_self(c, free_var_bindings(c, block_ret)) || self_t
        end
        # Compiler primitives have empty bodies: their type is known here
        # or not at all (an empty body would summarise as Nil).
        if prim = primitive_name(item)
          return primitive_return(prim, c)
        end
        # Unannotated def: summary of its body for this call shape.
        t = summary(c, block_ret).returns
        return t if t == @table.no_return || t == @table.pending
        return nil if @table.unknown?(t)
        r = Subst.apply(@table, t, free_var_bindings(c, block_ret))
        return still_open?(r, c) ? nil : r
      end
      tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings, m.site.item.object_id)
      ret = TypeExprParser.parse(text, @table, m.owner, tparams, self_t, file: m.site.file)
      # `def f : Void` returns nil (the compiler's `Void` return).
      return nil_t if ret == @table.void
      declared = Subst.apply(@table, @table.virtualize(ret), free_var_bindings(c, block_ret))
      return nil if still_open?(declared, c)
      # An abstract def with an annotation narrows to the join of its
      # implementations' returns when the annotation could be narrowed
      # (`abstract def area : Number` with Float64 impls gives Float64);
      # otherwise the annotation.
      return declared if @table[self_t].virtual
      if sig.is_abstract
        if narrowed_by_body?(declared) && (vr = virtual_return(c, block_ret)) &&
           !@table.unknown?(vr) && !still_open?(vr, c) && !bare_generic?(vr) &&
           subtypes?(vr, declared) && !subtype?(declared, vr)
          return vr
        end
        return declared
      end
      # The annotation is a restriction: the compiler gives the call the
      # body's type when that one is narrower (`def f : Number; 1; end`
      # is Int32 at the call). A compiler fact has the body the compiler
      # typed, when it could be exported; expanded macro defs carry bodies
      # via exact source, `ExpansionStore`, or an attached compiler fact.
      # Summarising every annotated def would blow the summary budget, so
      # only when the annotation can be narrowed: a named type with subtypes,
      # or a union with 2+ non-nil members or a `T?` whose T has subtypes
      # (nothing narrower exists otherwise). A body naming a bare generic
      # (`@raw.as?(Hash)`) keeps the annotation.
      if item.kind.def? && body_source?(item) && narrowed_by_body?(declared) && body_statements?(m.site) && !overridden_below?(c)
        body = Subst.apply(@table, summary(c, block_ret).returns, free_var_bindings(c, block_ret))
        if !still_open?(body, c) && !@table.unknown?(body) && !bare_generic?(body) && subtypes?(body, declared) && !subtype?(declared, body)
          return body
        end
      end
      declared
    end

    # A def whose body a summary can read: written in a file, expanded by the
    # declaration macro evaluator (exact source, expansion text, or attached
    # compiler fact), or a compiler fact that carries the materialised body.
    private def body_source?(item : Items::Item) : Bool
      return true if item.origin.source?
      return !item.fact_body.nil? if item.origin.compiler?
      return true if item.origin.macro? && !item.builtin_macro_item? && (item.exact_source? || !item.expansion.nil? || map.attached_facts.has_key?(item.object_id))
      false
    end

    # `:pointer_malloc` of `@[Primitive(:pointer_malloc)]`.
    private def primitive_name(item : Items::Item) : String?
      item.annotations.each do |a|
        if m = a.match(/\A:{0,2}Primitive\(:(\w+)/)
          return m[1]
        end
      end
      nil
    end

    # Types of the primitives declared without a return type (the others
    # use their declared one).
    private def primitive_return(prim : String, c : CallCandidate) : TyId?
      self_t = c.self_type
      case prim
      when "class"
        # Per receiver member: `(Int32 | String).class` is a union of
        # metaclasses; `self_type` is one member already. A metaclass's
        # class is `Class`.
        st = @table[self_t]
        return nil if st.kind.unknown?
        st.kind.metaclass? ? @table.named?("Class") : @table.metaclass(self_t)
      when "pointer_malloc", "pointer_new"
        self_t
      end
    end

    MAX_VIRTUAL = 8

    # Join of the returns of an abstract def's implementations in the
    # descendants of the receiver type (at most MAX_VIRTUAL of them).
    private def virtual_return(c : CallCandidate, block_ret : TyId?) : TyId?
      recv = @table[c.self_type]
      return nil unless recv.kind.named?
      name = c.match.site.item.name
      class_side = !!(c.match.site.item.signature.try(&.receiver) || c.match.class_method)
      impls = [] of TyId
      map.descendants(recv.def_id.not_nil!).each do |d|
        info = map[d]
        site, site_owner = if class_side
                             map.lookup_class_member(d, name).find { |(s, _)| s.item.kind.def? && !s.item.signature.try(&.is_abstract) } || next
                           else
                             sites = info.members[name]? || next
                             s = sites.find { |x| x.item.kind.def? && !x.item.signature.try(&.is_abstract) } || next
                             {s, d}
                           end
        sub = @table.named(d, @table.owner_type_params(d))
        bindings = class_side ? class_generic_bindings_for(d, EMPTY_ARGS, site_owner) : generic_bindings_for(d, EMPTY_ARGS, site_owner)
        cand = resolver.bind(MethodMatch.new(site, site_owner, bindings, class_method: class_side), sub,
          CallSite.new(c.matched_arg_types[0, c.arg_params.size].map { |t| CallArg.new(t) }, [] of {String, CallArg}, false, !block_ret.nil?)) || next
        t = declared_return(cand, block_ret) || return nil
        impls << t
        return nil if impls.size > MAX_VIRTUAL
      end
      impls.empty? ? nil : union_or_unknown(impls)
    end

    # Receiver and argument bindings, plus `forall` vars bound from the
    # block's value (`& : T -> U`).
    private def free_var_bindings(c : CallCandidate, block_ret : TyId?) : Hash(TyId, TyId)
      open = open_owner_params(c)
      bindings = arg_bindings(c, keep_open: true)
      m = c.match
      sig = m.site.item.signature || return bindings
      if (!sig.free_vars.empty? || open) && block_ret && (bp = sig.params.find(&.kind.block?)) && (r = bp.restriction)
        tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings, m.site.item.object_id)
        pt = TypeExprParser.parse(r, @table, m.owner, tparams, c.self_type, file: m.site.file)
        if @table[pt].kind.proc?
          ret_pat = @table[pt].args.last
          Subst.unify(@table, ret_pat, as_ancestor(block_ret, ret_pat), bindings)
        end
      end
      close_owner_params(c, bindings)
      bindings
    end

    # A type param left after substitution that belongs to the callee (e.g.
    # an unbound `forall` var or open owner param), rather than a caller's
    # own TypeParam flowing through.
    private def still_open?(t : TyId, c : CallCandidate? = nil) : Bool
      if c
        callee_scope = c.match.site.item.object_id
        open_owner = open_owner_params(c) ? c.match.owner : nil
        return contains_callee_param?(t, callee_scope, open_owner)
      end
      ty = @table[t]
      return !@ctx.scope(@table).values.includes?(t) if ty.kind.type_param?
      ty.args.any? { |x| still_open?(x) }
    end

    private def contains_callee_param?(t : TyId, callee_scope : UInt64, open_owner : Semantics::TypeId?) : Bool
      ty = @table[t]
      if ty.kind.type_param?
        return false if @ctx.scope(@table).values.includes?(t)
        return true if callee_scope != 0_u64 && ty.def_scope == callee_scope
        return true if open_owner && ty.def_id == open_owner && ty.def_scope == 0_u64
        return false
      end
      ty.args.any? { |x| contains_callee_param?(x, callee_scope, open_owner) }
    end

    # `self` in a method's signature: the receiver instance type.
    private def self_for(receiver_type : TyId) : TyId
      t = @table[receiver_type]
      t.kind.metaclass? ? t.args[0] : receiver_type
    end

    # Whether a narrower body type is possible. A named annotation can
    # narrow when it has subtypes in this program (`Number` has Int32,
    # `Marten::Conf::Settings` has its namespaces). A union annotation can
    # narrow when it has 2+ non-nil members (`Int32 | String`), or when a
    # non-nil member has subtypes (`Base?` with `Foo < Base`). A concrete
    # leaf type cannot be narrowed (`Foo?` keeps its annotation).
    private def narrowed_by_body?(declared : TyId) : Bool
      Infer.narrowed_by_body?(@table, declared)
    end

    protected def self.narrowed_by_body?(table : TypeTable, declared : TyId) : Bool
      ty = table[declared]
      if ty.kind.union?
        non_nil = table.members(declared).reject { |m| table.nil_type?(m) }
        return true if non_nil.size >= 2
        return non_nil.any? { |m| named_with_subtypes?(table, m) }
      end
      named_with_subtypes?(table, declared)
    end

    # A named type with subtypes in this program: something narrower than
    # the annotation exists.
    private def self.named_with_subtypes?(table : TypeTable, t : TyId) : Bool
      ty = table[t]
      return false unless ty.kind.named?
      id = ty.def_id || return false
      !table.def_map.subtypes(id).empty?
    end

    # Whether a descendant of the receiver's type overrides the called
    # def (own defs, included modules, reopenings and macro-generated
    # overrides count). Exact runtime targets can narrow independently.
    private def overridden_below?(c : CallCandidate) : Bool
      # A top-level def has no receiver to override it through; its call
      # sites bind an unknown self type.
      return false if c.match.owner == Semantics::DefMap::PROGRAM
      recv = @table[c.self_type]
      return true unless recv.kind.named?
      return false unless recv.virtual || map[recv.def_id.not_nil!].kind.module?
      name = c.match.site.item.name
      class_side = !!(c.match.site.item.signature.try(&.receiver) || c.match.class_method)
      key = class_side ? "self.#{name}" : name
      overridden_below?(recv.def_id.not_nil!, key)
    end

    # Whether a descendant of *recv_id* defines *key* beyond the defs
    # *recv_id* itself offers (the cached core of the candidate check).
    private def overridden_below?(recv_id : Semantics::TypeId, key : String) : Bool
      k = {recv_id, key}
      @overridden_below.fetch(k) do
        @overridden_below[k] = Infer.overridden_below?(map, recv_id, key)
      end
    end

    protected def self.overridden_below?(map : Semantics::DefMap, recv_id : Semantics::TypeId, key : String) : Bool
      if key.starts_with?("self.")
        name = key[5..]
        visible = map.lookup_class_member(recv_id, name).map(&.[0])
        map.descendants(recv_id).any? do |d|
          map.lookup_class_member(d, name).any? { |(s, _)| s.item.kind.def? && !visible.includes?(s) }
        end
      else
        visible = map.lookup_member(recv_id, key)
        map.descendants(recv_id).any? do |d|
          map.lookup_member(d, key).any? { |s| s.item.kind.def? && !visible.includes?(s) }
        end
      end
    end

    # Whether the def at *site* has a body with statements. A stub
    # (`def f : T` with nothing in it, as the spec prelude writes) has no
    # body type to prefer over the annotation.
    private def body_statements?(site : Semantics::Site) : Bool
      node = @source_loader.try(&.call(site)) || return false
      body = node.field(Syntax::Field::Body) || return false
      body.named_children.any? { |c| !c.kind.comment? }
    end

    # Summary of a candidate's body for this call: params without a
    # restriction take the argument types bound to them.
    private def summary(c : CallCandidate, block_ret : TyId? = nil) : Summaries::Summary
      cache = @summaries || return Summaries::Summary.new(@table.unknown, [] of TyId)
      loader = @source_loader || return cache.unknown_summary
      m = c.match
      sig = m.site.item.signature
      return cache.unknown_summary if sig.try(&.is_abstract)
      is_class_method = !!(sig.try(&.receiver) || m.class_method)
      body_self = if is_class_method && !@table.unknown?(c.self_type) && !@table[c.self_type].kind.metaclass?
                    @table.metaclass(c.self_type)
                  else
                    c.self_type
                  end
      args = [] of TyId
      omitted = [] of Int32
      if sig
        args = Array(TyId).new(sig.params.size, @table.unknown)
        bound = Set(Int32).new
        (c.arg_params + c.named_params).each_with_index do |pi, i|
          next unless pi
          bound << pi
          next unless t = c.effective_arg_type(i)
          next unless sig.params[pi].kind.positional?
          # Restricted params take their narrowed/cast MatchedCall type:
          # `pick(x : Base)` with `SubA | String` specializes with `SubA`,
          # and `u_cast(x : Int64 | String)` with `1` specializes with `Int64`.
          # When `t` equals the parameter's own un-substituted restriction,
          # leave the slot Unknown so canonical summary keys omit redundant
          # `t == rt` restrictions.
          if rtext = sig.params[pi].restriction
            next if @table.unknown?(t)
            rt = resolver.restriction(c, pi) || next
            next unless resolver.matches_exactly(t, rt).compatible?
            next if t == rt && raw_param_restriction_equals?(m, sig, rtext, body_self, t)
          end
          args[pi] = t
        end
        # `*xs` / `**opts`: the tuple of the arguments they collect (only
        # when the call's shape is known: no splatted arguments).
        splat_param_types(c, sig).each { |pi, t| args[pi] = t }
        # Omitted params with defaults: let `inner`'s lowered default
        # expressions flow into their parameter bindings (only when no
        # splat/double-splat hides whether the param was supplied).
        if !c.omitted_params.empty?
          omitted = c.omitted_params
        elsif c.structural.compatible?
          sig.params.each_with_index do |p, i|
            next if bound.includes?(i) || !p.kind.positional? || p.default.nil?
            omitted << i
          end
        end
      end
      # An unresolved block has no slot yet. Its Pending yield must let a
      # loop's initial accumulator seed the next iteration. Only widening
      # an observed return value may put explicit Unknown in this slot.
      known_block = if block_ret && !@table.unknown?(block_ret) && block_ret != @table.pending && block_value_used?(m.site, sig)
                      block_ret
                    else
                      nil
                    end
      shape = known_block ? args + [known_block] : args
      cache.get(
        m.site,
        body_self,
        shape,
        omitted: omitted,
        has_block_slot: !known_block.nil?,
      ) do |eff_args, eff_omitted|
        node = loader.call(m.site) || next nil
        owner = map[m.owner]
        fvars = sig.try(&.free_vars) || [] of String
        tparams = owner.type_params + fvars
        pscope = @table.param_scope(m.owner, fvars, m.site.item.object_id)
        ctx = DefContext.new(m.owner, body_self, tparams, pscope)
        n = sig.try(&.params.size) || 0
        pargs = positional_param_args(sig, eff_args.size > n ? eff_args[0, n] : eff_args)
        pomitted = positional_omitted_params(sig, eff_omitted)
        yval = eff_args.size > n ? eff_args[n]? : nil

        if (expander = @def_body_expander) && node.kind.method_def? && Infer.def_body_needs_expansion?(node)
          scope = if @table.unknown?(c.self_type) && m.owner == Semantics::DefMap::PROGRAM
                    @table.named(Semantics::DefMap::PROGRAM)
                  elsif @table[c.self_type].kind.metaclass?
                    @table[c.self_type].args[0]
                  else
                    c.self_type
                  end
          # Expansion sees the original generic bindings. Never store a
          # concrete expansion under a key that widened those inputs.
          next cache.unknown_summary if eff_args != shape && (!fvars.empty? || open_owner_params(c))
          macro_bindings = to_macro_bindings(m.bindings, free_var_bindings(c, yval), m.owner, m.site.item.object_id)
          if expanded_src = expander.call(m.site, node, m.owner, scope, macro_bindings)
            expanded_summary = Syntax::Parser.with_tree(expanded_src) do |etree|
              next nil.as(Summaries::Summary?) if etree.has_error?
              enode = etree.root.named_children.first?
              next nil.as(Summaries::Summary?) unless enode && enode.kind.method_def?
              infer_summary_node(enode, etree, ctx, loader, cache, m.site, pargs, pomitted, yval).as(Summaries::Summary?)
            end
            next expanded_summary if expanded_summary
          end
        end

        infer_summary_node(node, node.tree, ctx, loader, cache, m.site, pargs, pomitted, yval)
      end
    end

    private def raw_param_restriction_equals?(
      m : MethodMatch,
      sig : Items::Signature,
      rtext : String,
      body_self : TyId,
      t : TyId,
    ) : Bool
      pscope = @table.param_scope(m.owner, sig.free_vars, m.site.item.object_id)
      raw = TypeExprParser.parse(rtext, @table, m.owner, pscope, body_self, file: m.site.file)
      @table.virtualize(raw) == t
    end

    private def infer_summary_node(
      node : Syntax::Node,
      tree : Syntax::Tree,
      ctx : DefContext,
      loader : SourceLoader,
      cache : Summaries,
      site : Semantics::Site,
      pargs : Array(TyId),
      pomitted : Set(Int32)?,
      yval : TyId?,
    ) : Summaries::Summary
      prepared = cache.prepared_bodies.fetch(site.file, node, map.flags)
      inner = Infer.new(prepared, ctx, @table)
      inner.source_loader = loader
      inner.summaries = cache
      inner.summary_depth = summary_depth
      inner.summarising = true
      inner.current_def = site
      inner.param_args = pargs
      inner.omitted_params = pomitted
      inner.yield_value = yval
      inner.macro_expander = @macro_expander
      inner.def_body_expander = @def_body_expander
      inner.file = site.file
      inner.with_tree(tree).run
      yields = inner.yield_types.map { |ts| union_or_unknown(ts) }
      Summaries::Summary.new(inner.opaque_macros? ? @table.unknown : inner.return_type, yields, inner.with_self)
    end

    # True when a `method_def` body (or its `rescue`/`else`/`ensure` clauses)
    # contains inline macro syntax that `HIR::LowerBody` cannot lower directly
    # (`{% begin %}`, `{{ }}`, `{% for %}`, `{% %}`, `{% verbatim %}`, or
    # non-`flag?` / non-plain `{% if %}`/`{% unless %}`).
    def self.def_body_needs_expansion?(node : Syntax::Node) : Bool
      return false unless node.kind.method_def?
      body = node.field(Syntax::Field::Body)
      rescues = node.fields(Syntax::Field::Rescue)
      else_n = node.field(Syntax::Field::Else)
      ensure_n = node.field(Syntax::Field::Ensure)

      # Fast byte scan before walking CST: 95%+ of defs contain no macro tags.
      start_b = body ? body.start_byte : (rescues.first?.try(&.start_byte) || else_n.try(&.start_byte) || ensure_n.try(&.start_byte))
      return false unless start_b
      slice = node.tree.text.byte_slice(start_b, node.end_byte - start_b)
      return false unless slice.includes?("{%") || slice.includes?("{{")

      found = false
      check = ->(region : Syntax::Node) do
        return if found
        region.walk do |m|
          next false if found || m.kind.method_def? || m.kind.macro_def?
          case m.kind
          when .macro_begin?, .macro_expression?, .macro_for?, .macro_statement?, .macro_verbatim?, .macro_var?
            found = true
            next false
          when .macro_if?, .macro_unless?
            unless plain_flag_macro_if?(m)
              found = true
            end
            next false
          end
          true
        end
      end

      check.call(body) if body
      rescues.each { |r| check.call(r) if r.named? }
      check.call(else_n) if else_n
      check.call(ensure_n) if ensure_n
      found
    end

    # True when every branch in a `{% if/unless/elsif/else %}` chain has a pure
    # `flag?` condition and a plain Crystal body parseable by `Tree#macro_branch`.
    private def self.plain_flag_macro_if?(node : Syntax::Node) : Bool
      cur = node.as(Syntax::Node?)
      while n = cur
        cond_node = n.field(Syntax::Field::Cond)
        return false unless cond_node && !Items::Cond.parse(cond_node).has_unknown?
        if th = n.field(Syntax::Field::Then)
          return false unless plain_branch_body?(th)
        end
        alt = n.field(Syntax::Field::Else)
        if alt && alt.kind.macro_elsif?
          cur = alt
        else
          if alt && (b = alt.field(Syntax::Field::Body))
            return false unless plain_branch_body?(b)
          end
          cur = nil
        end
      end
      true
    end

    private def self.plain_branch_body?(body : Syntax::Node) : Bool
      kids = body.named_children
      return true if kids.empty?
      return false unless kids.all?(&.kind.macro_content?)
      !body.tree.macro_branch(body).nil?
    end

    # Types of a candidate's `*splat` (Tuple of its arguments) and
    # `**double_splat` (NamedTuple of the extra named arguments) params.
    private def splat_param_types(c : CallCandidate, sig : Items::Signature) : Hash(Int32, TyId)
      result = {} of Int32 => TyId
      return result unless c.structural.compatible?
      sig.params.each_with_index do |p, pi|
        next unless p.name
        case p.kind
        when .splat?
          elems = c.arg_params.each_with_index.select { |(x, _)| x == pi }.map { |(_, i)| c.effective_arg_type(i) || @table.unknown }.to_a
          result[pi] = @table.tuple(elems)
        when .double_splat?
          names = [] of String
          types = [] of TyId
          site_named = c.named_params
          site_named.each_with_index do |x, i|
            next unless x == pi
            names << (c.named_names[i]? || "?")
            types << (c.effective_arg_type(c.arg_params.size + i) || @table.unknown)
          end
          result[pi] = @table.named_tuple(names, types)
        end
      end
      result
    end

    # Signature-indexed args → order of param bindings in the body (block
    # params are bindings too; `*`/`**` markers without names are not).
    private def positional_param_args(sig : Items::Signature?, args : Array(TyId)) : Array(TyId)
      return [] of TyId unless sig
      result = [] of TyId
      sig.params.each_with_index do |p, i|
        next if p.name.nil? # bare `*` / `&`
        result << (args[i]? || @table.unknown)
      end
      result
    end

    # Signature-indexed omitted param positions → binding-order param indices.
    private def positional_omitted_params(sig : Items::Signature?, omitted : Array(Int32)?) : Set(Int32)?
      return nil unless sig && omitted && !omitted.empty?
      result = Set(Int32).new
      bi = 0
      sig.params.each_with_index do |p, i|
        next if p.name.nil? # bare `*` / `&`
        result << bi if omitted.includes?(i)
        bi += 1
      end
      result.empty? ? nil : result
    end

    # Joined types of each `yield` argument in the candidate's body, with
    # the receiver's and call arguments' generic/`forall` bindings.
    private def yield_summary(m : MethodMatch, receiver_type : TyId, c : CallCandidate? = nil, block_ret : TyId? = nil) : Array(TyId)
      return [] of TyId if summary_depth <= 0
      cand = c || return [] of TyId
      bindings = block_ret ? free_var_bindings(cand, block_ret) : arg_bindings(cand)
      summary(cand, block_ret).yields.map do |t|
        r = Subst.apply(@table, t, bindings)
        still_open?(r, cand) ? @table.unknown : r
      end
    end

    # Number of parameters the call's block takes, from the candidates'
    # yield summaries. A body with `yield *args` has no textual arity
    # (`Typing#block_param_names` returns nil for it), but its summary
    # knows the count. Nil when no candidate yields or they disagree.
    def block_arity(res : CallResolution) : Int32?
      sizes = Set(Int32).new
      res.candidates.each do |c|
        ts = yield_summary(c.match, c.self_type, c)
        next if ts.empty?
        # A splat over an unknown tuple is one unknown yield: no count.
        return nil if ts.size == 1 && @table.unknown?(ts[0])
        sizes << ts.size
      end
      sizes.size == 1 ? sizes.first : nil
    end

    # Return type of `recv.name(args)` (used by op-assign).
    private def call_return(recv : TyId, name : String, args : Array(TyId), block_ret : TyId?) : TyId?
      return nil if @table.unknown?(recv)
      site = CallSite.new(args.map { |a| CallArg.new(a) }, [] of {String, CallArg}, false, false)
      res = resolver.resolve(method_groups(recv, name), site)
      if b = builtin_return(res, recv, name, args)
        return b
      end
      t = return_type_of(res, block_ret)
      @table.unknown?(t) ? nil : t
    end

    private def to_macro_bindings(
      recv_bindings : Hash(TyId, TyId),
      call_bindings : Hash(TyId, TyId),
      owner : Semantics::TypeId,
      def_scope : UInt64,
    ) : Hash(String, TyId)?
      result = {} of String => TyId
      owner_info = map[owner]
      intrinsic_t = owner_info.type_params.empty? && owner_info.full_name.in?("Tuple", "NamedTuple")
      # Inherited bindings first, then owner's own params, then method `forall` vars.
      3.times do |tier|
        {recv_bindings, call_bindings}.each do |src|
          src.each do |k, v|
            next if @table.unknown?(v) || v == @table.pending
            kt = @table[k]
            name = kt.param || next
            k_tier = if def_scope != 0_u64 && kt.def_scope == def_scope
                       2
                     elsif kt.def_id == owner && kt.def_scope == 0_u64
                       1
                     else
                       0
                     end
            next unless k_tier == tier
            next if k_tier == 0 && intrinsic_t && name == "T"
            result[name] = v
          end
        end
      end
      result.empty? ? nil : result
    end
  end
end
