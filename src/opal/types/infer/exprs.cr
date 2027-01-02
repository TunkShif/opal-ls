module Opal::Types
  class Infer
    # -- visitor ---------------------------------------------------------------

    # Transfer function of one `Eval` operation; operands were evaluated by
    # earlier operations.
    private def eval_expr(id : HIR::ExprId) : TyId
      e = @body.expr(id)
      @eval_at = e.range.start
      @eval_scope = e.scope
      ty = case e.kind
           when .literal?      then literal(e)
           when .nop?          then @table.named!("Nil")
           when .local_ref?    then e.binding.try { |b| @env[b]? } || @table.unknown
           when .self?         then self_at(e)
           when .instance_var? then ivar_type(e.name.not_nil!, class_var: false)
           when .class_var?    then ivar_type(e.name.not_nil!, class_var: true)
           when .const?        then const_type(e)
           when .assign?       then visit_assign(e)
           when .multi_assign? then visit_multi_assign(e)
           when .op_assign?    then visit_op_assign(e)
           when .type_decl?    then visit_type_decl(e)
           when .call?         then visit_call(e)
           when .if?, .unless?, .macro_if?, .case?, .begin?, .and?, .or?
             merge_type(id)
           when .while?, .until? then merge_type(id)
           when .seq?            then e.children.last?.try { |c| operand(c) } || nil_t
           when .not?            then @table.named!("Bool")
           when .collection?     then collection(e)
           when .type_of?
             # `typeof(a, b)` as a value is the type: its metaclass.
             ts = e.children.map { |c| operand(c) }
             ts.empty? ? @table.unknown : @table.metaclass(union_or_unknown(ts))
           when .proc_literal? then eval_proc(e)
           when .block?
             # `&proc` passes a value; literal and `&.foo` blocks merge
             # their exits (preserving pass-through `Pending` yields as
             # unknown rather than `NoReturn`).
             e.syntax.block_argument? ? (e.children.first?.try { |c| operand(c) } || @table.unknown) : block_merge_type(id)
           when .splat?, .double_splat? then e.children.first?.try { |c| operand(c) } || @table.unknown
           when .return?, .break?, .next?
             @jump_values[id] = e.children.size > 1 ? @table.tuple(e.children.map { |c| operand(c) }) : nil_t
             @table.no_return
           when .yield?
             ts = yield_arg_types(e)
             ts = [] of TyId if @replaying
             if (r = e.receiver) && !@replaying
               rt = operand(r)
               @with_self = (ws = @with_self) ? join(ws, rt) : rt
             end
             if @main_pass && !@replaying
               ts.each_with_index do |t, i|
                 (@yield_types[i]? || (@yield_types << [] of TyId; @yield_types[i])) << t
               end
             end
             # Value of the caller's block, when the summary was asked for
             # one call site; otherwise NoReturn: the block's value is not
             # known yet and contributes nothing (`Pending` seed), so
             # `memo = yield memo, e` keeps memo's other assignments.
             @yield_value || (@summarising ? @table.pending : @table.unknown)
           when .other?
             case e.syntax
             when .uninitialized_var?
               e.type_text.try { |t| @table.virtualize(parse_type(t, e)) } || @table.unknown
             when .pointerof?
               e.children.first?.try { |c| @table.named?("Pointer", [operand(c)]) } || @table.unknown
             when .sizeof?, .instance_sizeof?, .alignof?, .instance_alignof?, .offsetof?
               @table.named!("Int32")
             when .method_proc?
               method_proc_type(e)
             when .nilable_constant?
               e.type_text.try { |tt| t = parse_type(tt, e); @table.unknown?(t) ? nil : @table.metaclass(t) } || @table.unknown
             else
               @table.unknown
             end
           when .global? then special_var_type(e)
           else
             @table.unknown
           end
      @types[id] = ty
      ty
    end

    # `->recv.name(T, U)`: Proc(T, U, R) with R the return of the overload
    # those param types select.
    private def method_proc_type(e : HIR::Expr) : TyId
      name = e.name || return @table.unknown
      params = (e.type_text || "").split('\u0000', remove_empty: true).map { |t| @table.virtualize(parse_type(t, e)) }
      return @table.unknown if params.any? { |p| @table.unknown?(p) }
      recv = e.receiver.try { |r| operand(r) } || implicit_self(e)
      groups = method_groups(recv, name)
      groups = [{@table.unknown, top_level_sites(name)}] if groups.empty? && e.receiver.nil?
      site = CallSite.new(params.map { |p| CallArg.new(p) }, [] of {String, CallArg}, false, false)
      ret = return_type_of(resolver.resolve(groups, site), nil)
      @table.proc(params, ret)
    end

    # `$~` / `$1` (the last regex match in this scope): `$~` and `$1` raise
    # when there is no match, the `?` forms are nilable. `$?` is the last
    # `Process::Status`. Other globals are not modelled.
    private def special_var_type(e : HIR::Expr) : TyId
      return @table.unknown unless e.syntax.special_variable?
      name = e.name || return @table.unknown
      t = case name.rchop('?')
          when "$~"        then @table.named?("Regex::MatchData")
          when "$?"        then @table.named?("Process::Status")
          when /\A\$\d+\z/ then @table.named?("String")
          end
      t ||= @table.unknown
      name.ends_with?('?') && !@table.unknown?(t) ? @table.nilable(t) : t
    end

    # Namespace lookup for code outside defs (`class Foo; self.x; end`),
    # set by the caller; nil inside defs.
    property type_body_self : Proc(UInt32, TyId?)? = nil
    # Namespace at an offset of a file body (`class Foo; X; end` looks up
    # `X` in Foo); nil inside defs, whose namespace is `@ctx.ns`.
    property type_body_ns : Proc(UInt32, Semantics::TypeId)? = nil
    # Offset of the expression being evaluated (for `type_body_ns`).
    @eval_at = 0_u32

    # Namespace for constant and type lookups at the current expression.
    private def lookup_ns : Semantics::TypeId
      @type_body_ns.try(&.call(@eval_at)) || @ctx.ns
    end

    private def self_at(e : HIR::Expr) : TyId
      if narrowed = @env[SELF_BINDING]?
        return narrowed
      end
      self_type_at(e.range.start)
    end

    # `self` at *offset*: the enclosing type's metaclass inside a
    # file-level type body or `def self.x`, else the body's instance
    # self.
    def self_type_at(offset : UInt32) : TyId
      @type_body_self.try(&.call(offset)) || @ctx.self_type
    end

    # Implicit receiver: `self` at the call site, or the `with x yield`
    # receiver of the innermost enclosing block that has one.
    private def implicit_self(e : HIR::Expr) : TyId
      unless @block_self.empty?
        cur = @parent[e.id]?
        while c = cur
          if ws = @block_self[c]?
            return ws
          end
          cur = @parent[c]?
        end
      end
      self_at(e)
    end

    # The `with x yield` receiver for code at *offset*, if inside such a
    # block.
    # Receiver type of a receiverless call: the block argument for
    # `&.foo`, the case subject for `when .foo?`; nil for other calls.
    def implicit_receiver_type(call_id : HIR::ExprId) : TyId?
      implicit_receiver(@body.expr(call_id))
    end

    def with_self_at(offset : UInt32) : TyId?
      @block_self.select { |id, _| @body.expr(id).range.contains?(offset) }
        .min_by? { |id, _| @body.expr(id).range.size }.try(&.[1])
    end

    # True when a block expression's return value can feed back into its own
    # block parameter types (e.g., `reduce` where `memo = yield memo, elem`).
    # False when every resolved candidate either has a fixed block restriction
    # whose param types do not depend on free vars, or uses `yield` only in
    # statement position (`each`, `times`, `tap`).
    private def closure_params_depend_on_block_value?(block_id : HIR::ExprId) : Bool
      owner_id = cfg.closure_owner[block_id]? || return false
      owner = @body.expr(owner_id)
      return false unless owner.kind.call?
      res = @resolutions[owner_id]? || return true
      return false if res.candidates.empty?
      res.candidates.any? do |c|
        item = c.match.site.item
        next true if item.kind.macro?
        sig = item.signature
        if sig && (bp = sig.params.find(&.kind.block?)) && (r = bp.restriction)
          # A block restriction like `& : T -> U` already fixes block param
          # types unless a `forall` free var appears in the parameter side.
          next true if sig.free_vars.any? { |fv| r.includes?(fv) }
          next false
        end
        block_value_used?(c.match.site, sig)
      end
    end

    private def with_yield_def?(site : Semantics::Site) : Bool
      yield_info(site).with_recv
    end

    # `with` receivers per block expression (from the callee's summary).
    @block_self = {} of HIR::ExprId => TyId

    # The `with x yield` receiver of *call*'s viable candidates.
    private def with_self_of(call : HIR::Expr) : TyId?
      return nil if summary_depth <= 0
      # Cheap textual pre-check: only defs whose source has `with ... yield`.
      static_res = @resolutions[call.id]? || resolve_call(call)
      recv_t = call.receiver.try { |r| operand(r) } || implicit_receiver(call)
      res = (name = call.name) ? runtime_dispatch_resolution(call, recv_t || implicit_self(call), name, static_res) : static_res
      cands = res.candidates.select { |c| with_yield_def?(c.match.site) }
      return nil if cands.empty?
      ts = cands.compact_map do |c|
        summary(c, nil).with_self.try { |t| Subst.apply(@table, t, c.match.bindings) }
      end
      ts.empty? ? nil : union_or_unknown(ts)
    end

    private def literal(e : HIR::Expr) : TyId
      case e.syntax
      when .integer?                                                   then int_literal(e.text || "")
      when .float_node?                                                then (e.text || "").ends_with?("f32") ? @table.named!("Float32") : @table.named!("Float64")
      when .string_node?, .chained_string?, .command?, .heredoc_start? then @table.named!("String")
      when .char_node?                                                 then @table.named!("Char")
      when .symbol_node?                                               then @table.named!("Symbol")
      when .true_node?, .false_node?                                   then @table.named!("Bool")
      when .nil_node?                                                  then @table.named!("Nil")
      when .regex_node?                                                then @table.named!("Regex")
      when .pseudo_constant?
        case e.text
        when "__LINE__", "__END_LINE__" then @table.named!("Int32")
        when "__FILE__", "__DIR__"      then @table.named!("String")
        else                                 @table.unknown
        end
      else @table.unknown
      end
    end

    INT_SUFFIXES = %w(i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64)

    private def int_literal(text : String) : TyId
      INT_SUFFIXES.each do |suf|
        if text.ends_with?(suf) && !text.starts_with?("0x")
          name = suf.starts_with?('i') ? "Int#{suf[1..]}" : suf.starts_with?('u') ? "UInt#{suf[1..]}" : "Float#{suf[1..]}"
          return @table.named!(name)
        end
      end
      if text.starts_with?("0x") && (m = text.match(/_?([iu]\d+)\z/))
        suf = m[1]
        return @table.named!(suf.starts_with?('i') ? "Int#{suf[1..]}" : "UInt#{suf[1..]}")
      end
      @table.named!(Infer.unsuffixed_int_type(text))
    end

    # Type of a suffix-less integer literal: Int32 if the value fits, else
    # Int64, else UInt64 (literals.md, integers).
    def self.unsuffixed_int_type(text : String) : String
      t = text.delete('_')
      neg = t.starts_with?('-')
      t = t.lchop('-').lchop('+')
      base = case t[0, 2]
             when "0x" then 16
             when "0o" then 8
             when "0b" then 2
             else           10
             end
      digits = base == 10 ? t : t[2..]
      v = digits.to_u128?(base) || return "Int32"
      if neg
        return "Int32" if v <= 2_u128**31
        return "Int64" if v <= 2_u128**63
      else
        return "Int32" if v < 2_u128**31
        return "Int64" if v < 2_u128**63
      end
      "UInt64"
    end

    private def collection(e : HIR::Expr) : TyId
      elems = [] of TyId
      # `*x` elements: a tuple contributes its elements; in arrays (and
      # array-likes) any enumerable contributes its element type.
      tuple_splat_unknown = false
      e.children.each do |c|
        ce = @body.expr(c)
        return @table.unknown if ce.kind.missing?
        unless ce.kind.splat?
          elems << operand(c)
          next
        end
        st = operand(c)
        t = @table[st]
        if t.kind.tuple?
          elems.concat(t.args)
        elsif e.syntax.tuple_node?
          tuple_splat_unknown = true
        else
          elems << (enumerable_element(st) || @table.unknown)
        end
      end
      return @table.unknown if tuple_splat_unknown
      named = e.named_args.map { |(n, v)| {n, operand(v)} }
      case e.syntax
      when .array_node?
        elem = e.type_text.try { |t| parse_type(t, e) } || (elems.empty? ? @table.unknown : union_or_unknown(elems))
        return @table.pending if e.type_text.nil? && elem == @table.pending
        @table.named!("Array", [elem])
      when .hash_node?
        if k = e.type_text
          @table.named!("Hash", [parse_type(k, e), e.type_text2.try { |v| parse_type(v, e) } || @table.unknown])
        else
          keys = elems.each_slice(2).map(&.first).to_a
          vals = elems.each_slice(2).compact_map(&.[1]?).to_a
          @table.named!("Hash", [union_or_unknown(keys), union_or_unknown(vals)])
        end
      when .tuple_node?
        @table.tuple(elems)
      when .named_tuple?
        @table.named_tuple(named.map(&.[0]), named.map(&.[1]))
      when .range_node?
        # `..2` / `1..`: the missing bound is Nil (lowering records which
        # bound a single child is).
        b, en = case elems.size
                when 2 then {elems[0], elems[1]}
                when 1 then e.type_text2 == "begin" ? {elems[0], nil_t} : {nil_t, elems[0]}
                else        {nil_t, nil_t}
                end
        @table.named!("Range", [b, en])
      when .array_like?, .hash_like?
        # `Set{1, 2}` → Set(Int32), `StringMap{"a" => 1}` → Hash(String, Int32),
        # `CustomMap{"a" => 1}` → CustomMap(String, Int32)
        name = e.type_text || return @table.unknown
        base = parse_type(name, e)
        return @table.unknown if @table.unknown?(base)
        bt = @table[base]
        return base unless bt.kind.named? && bt.args.empty?
        id = bt.def_id.not_nil!
        nparams = map[id].type_params.size
        args = if e.syntax.hash_like? && nparams == 2 && !elems.empty?
                 keys = elems.each_slice(2).map(&.first).to_a
                 vals = elems.each_slice(2).compact_map(&.[1]?).to_a
                 [union_or_unknown(keys), union_or_unknown(vals)]
               elsif nparams == 1 && !elems.empty?
                 [union_or_unknown(elems)]
               else
                 [] of TyId
               end
        @table.named(id, args)
      else
        @table.unknown
      end
    end

    # T of the `Enumerable(T)` (or `Iterator(T)`) ancestor of *t*.
    private def enumerable_element(t : TyId) : TyId?
      ty = @table[t]
      case ty.kind
      when .tuple?
        return union_or_unknown(ty.args)
      when .named?
        def_id = ty.def_id.not_nil!
        enum_id = map.lookup_path("::Enumerable") || return nil
        return nil unless map.ancestors(def_id).includes?(enum_id)
        bindings = generic_bindings_for(def_id, ty.args, enum_id)
        tparam = map[enum_id].type_params.first? || return nil
        # Bindings propagate through `include Enumerable(T)` refs.
        bindings[@table.type_param(tparam, enum_id)]?
      end
    end

    # Instance type of a metaclass (`typeof(x)` value → type of x).
    private def instance_of(t : TyId) : TyId
      ty = @table[t]
      ty.kind.metaclass? ? ty.args[0] : @table.unknown
    end

    private def union_or_unknown(ts : Array(TyId)) : TyId
      return @table.unknown if ts.empty?
      u = @table.union(ts)
      @table.member_count(u) > MAX_UNION ? @table.unknown : u
    end

    private def const_type(e : HIR::Expr) : TyId
      text = e.name || return @table.unknown
      shadowed = !map.shadowing_constant_owner(text, lookup_ns, file: @file).nil?
      # Type parameter in scope (`class Box(T)`, `forall T`) used as a value
      # (`T.new`, `foo(T)`, `N.times`): integer generic args (`StaticArray`'s `N`)
      # evaluate to `Int32`, type args to the metaclass of the (substituted) param.
      if !shadowed && !text.includes?("::") && (tp = @ctx.scope(@table)[text]?)
        resolved = Subst.apply(@table, tp, self_receiver_bindings)
        unless @table.unknown?(resolved)
          return @table[resolved].kind.number? ? @table.named!("Int32") : @table.metaclass(resolved)
        end
      end
      # `alias IntP = Pointer(Int32)` keeps its args through the parser
      # (lookup_path alone drops them).
      if !shadowed && !text.includes?('(') && (raw = alias_at(text)) && map[raw].kind.alias?
        t = parse_type(text)
        return @table.metaclass(t) unless @table.unknown?(t)
      end
      if !shadowed && (id = map.lookup_path(text, lookup_ns, file: @file))
        info = map[id]
        if info.kind.alias?
          # Alias to a non-path type (`alias Cb = Int32 -> Nil`).
          if (asite = info.sites.first?) && (target = asite.item.detail)
            return @table.metaclass(TypeExprParser.parse(target, @table, info.namespace || Semantics::DefMap::PROGRAM, file: asite.file))
          end
        end
        return @table.metaclass(generic_self(id, e))
      end
      # Constant value: `FOO = 1`.
      owner_path, sep, name = text.rpartition("::")
      owners = if sep.empty?
                 scope_chain
               elsif owner_path.empty?
                 [Semantics::DefMap::PROGRAM]
               else
                 [map.lookup_path(owner_path, lookup_ns, file: @file)].compact
               end
      owners.each do |o|
        const_file = sep.empty? && o == Semantics::DefMap::PROGRAM ? @file : nil
        if found = map.lookup_constant_site(o, name, file: const_file, include_private: sep.empty?)
          _, site = found
          # Enum members (including `@[Flags]` `None`/`All`) are values of the
          # enum, whatever their value text.
          if (eo = enum_owner(o, site))
            return @table.named(eo)
          end
          return const_value_type(site, o)
        end
      end
      # Defined by the compiler, with no source (`ARGC_UNSAFE`,
      # `Crystal::VERSION`).
      owners.each do |o|
        if entry = CompilerConstants.find(map[o].full_name, name)
          return TypeExprParser.parse(entry.type, @table, Semantics::DefMap::PROGRAM)
        end
      end
      # Inherited generic type parameter visible in a subtype's method body
      # (e.g. `class UserQuery; include Queryable(User); def f; T.new; end`).
      if !shadowed && !text.includes?("::")
        self_inst = self_for(@ctx.self_type)
        st = @table[self_inst]
        if st.kind.named? && (sid = st.def_id)
          owner = owner_type_id || sid
          unless map[owner].types.has_key?(text)
            gb = generic_bindings_for(sid, st.args, owner)
            if (own_bt = gb[@table.type_param(text, owner)]?) && !@table.unknown?(own_bt)
              return @table[own_bt].kind.number? ? @table.named!("Int32") : @table.metaclass(own_bt)
            end
            if found = gb.each.find { |(k, v)| @table[k].param == text && !@table.unknown?(v) }
              return @table[found[1]].kind.number? ? @table.named!("Int32") : @table.metaclass(found[1])
            end
          end
        end
      end
      @table.unknown
    end

    # Type of the constant declared at *site* in *owner* (hover): an enum
    # member is a value of its enum, else the value's type.
    def constant_type(site : Semantics::Site, owner : Semantics::TypeId) : TyId
      return @table.unknown unless site.item.kind.constant?
      enum_owner(owner, site).try { |eo| return @table.named(eo) }
      const_value_type(site, owner)
    end

    # Stateless entry point for hovering a constant without inferring a
    # surrounding body.
    def self.constant_type(
      map : Semantics::DefMap,
      table : TypeTable,
      site : Semantics::Site,
      owner : Semantics::TypeId,
      *,
      summaries : Summaries? = nil,
      source_loader : SourceLoader? = nil,
      macro_expander : MacroExpander? = nil,
      def_body_expander : DefBodyExpander? = nil,
    ) : TyId
      return table.unknown unless site.item.kind.constant?
      enum_owner(map, owner, site).try { |eo| return table.named(eo) }
      value = site.item.detail || return table.unknown
      t = value_text_type(value, table, owner, source_loader: source_loader, file: site.file)
      table.unknown?(t) ? const_expr_type(map, table, site, owner, summaries, source_loader, macro_expander, def_body_expander) : t
    end

    private def flags_enum?(id : Semantics::TypeId) : Bool
      map.flags_enum?(id)
    end

    # The type item *text* names, without following aliases.
    private def alias_at(text : String) : Semantics::TypeId?
      map.lookup_path_raw(text, lookup_ns, file: @file)
    end

    # The enum that declares *site* when *site* is one of its members
    # (lookup may find it through an ancestor of *from*).
    private def enum_owner(from : Semantics::TypeId, site : Semantics::Site) : Semantics::TypeId?
      Infer.enum_owner(map, from, site)
    end

    protected def self.enum_owner(map : Semantics::DefMap, from : Semantics::TypeId, site : Semantics::Site) : Semantics::TypeId?
      map.ancestors(from).find do |a|
        map[a].kind.enum? && map[a].members[site.item.name]?.try(&.includes?(site))
      end
    end

    # `value` of an enum: its base type (`enum E : UInt8`), Int32 by default.
    private def enum_base(id : Semantics::TypeId) : TyId
      info = map[id]
      site = info.sites.find { |s| s.item.header.try(&.base_type) != nil }
      base = site.try(&.item.header.try(&.base_type))
      base ? TypeExprParser.parse(base, @table, info.namespace || Semantics::DefMap::PROGRAM, file: site.try(&.file)) : @table.named!("Int32")
    end

    # `Array(Int32)` as an expression: metaclass of the instantiated type.
    private def generic_self(id : Semantics::TypeId, e : HIR::Expr) : TyId
      text = e.name.not_nil!
      return @table.named(id) unless text.includes?('(')
      t = TypeExprParser.parse(text, @table, lookup_ns, @ctx.scope(@table), typeofs: typeof_map(e), file: @file)
      Subst.apply(@table, t, self_receiver_bindings)
    end

    @const_cache = {} of {Int32, UInt32, String} => TyId

    # Infers a constant's type from its value text by parsing it as a tiny
    # expression: literals and `T.new` only.
    private def const_value_type(site : Semantics::Site, owner : Semantics::TypeId) : TyId
      value = site.item.detail || return @table.unknown
      key = {owner.value, site.file.value, site.item.name}
      @const_cache[key] ||= begin
        t = Infer.value_text_type(value, @table, owner, source_loader: @source_loader, file: site.file)
        @table.unknown?(t) ? const_expr_type(site, owner) : t
      end
    end

    MAX_CONST_BYTES = 4096

    # Builds a synthetic assignment containing the first ~1 KB of a big
    # literal value, closed off after the last complete top-level entry:
    # `Slice(UInt64).literal(1, 2, 3, ...)` → `Slice(UInt64).literal(1, 2)`,
    # `{"a" => 1, ...}` → `{"a" => 1}`.
    private def self.truncated_value_src(text : String) : String?
      stripped = text.strip
      if stripped.starts_with?("begin") && stripped.ends_with?("end")
        # `begin; data = Array(T).new(n); put(...) x1000; data; end`: keep
        # the first statements and the final value.
        lines = stripped.lines
        body = lines[1, Math.min(4, lines.size - 2)] + lines[-2..-2]
        return "x = begin\n" + body.join('\n') + "\nend"
      end
      truncated = Syntax::Scan.truncate_collection_prefix(text) || return nil
      "x = " + truncated
    end

    # Infers a constant's value expression (`%w(a b)`, `[1, 2]`, calls) as
    # a tiny body in the owner's namespace, through the summary cache.
    private def const_expr_type(site : Semantics::Site, owner : Semantics::TypeId) : TyId
      Infer.const_expr_type(map, @table, site, owner, @summaries, @source_loader, @macro_expander, @def_body_expander)
    end

    protected def self.const_expr_type(
      map : Semantics::DefMap,
      table : TypeTable,
      site : Semantics::Site,
      owner : Semantics::TypeId,
      summaries : Summaries?,
      source_loader : SourceLoader?,
      macro_expander : MacroExpander?,
      def_body_expander : DefBodyExpander? = nil,
    ) : TyId
      cache = summaries || return table.unknown
      loader = source_loader || return table.unknown
      self_t = owner == Semantics::DefMap::PROGRAM ? table.unknown : table.metaclass(table.named(owner))
      # Big data tables (`POW10_SPLIT = [...]` with thousands of entries)
      # are typed from a prefix: their first elements decide the element
      # type in practice, and lowering them all costs hundreds of ms.
      cache.get(site, self_t, [] of TyId) do
        truncated_tree : Syntax::Tree? = nil
        begin
          rhs = if site.item.range.size > MAX_CONST_BYTES
                  # Data table: infer a truncated copy (first entries) rather
                  # than parsing thousands of elements.
                  src = truncated_value_src(site.item.detail || "") || next nil
                  truncated_tree = Syntax::Parser.parse(src)
                  truncated_tree.root.named_child(0).try(&.field(Syntax::Field::Rhs)) || next nil
                else
                  node = loader.call(site) || next nil
                  node.field(Syntax::Field::Rhs) || next nil
                end
          ctx = DefContext.new(owner, self_t, map[owner].type_params)
          inner = Infer.new(HIR::LowerBody.lower(rhs), ctx, table)
          inner.source_loader = loader
          inner.summaries = cache
          inner.summarising = true
          inner.macro_expander = macro_expander
          inner.def_body_expander = def_body_expander
          inner.file = site.file
          inner.with_tree(rhs.tree).run
          Summaries::Summary.new(inner.return_type, [] of TyId)
        ensure
          truncated_tree.try(&.dispose)
        end
      end.returns.tap { |t| return table.unknown if t == table.pending }
    end

    def self.value_text_type(value : String, table : TypeTable, ns : Semantics::TypeId,
                             type_params : Enumerable(String) = [] of String,
                             *, source_loader : SourceLoader? = nil, file : FileId? = nil) : TyId
      v = value.strip
      return table.unknown if v.empty?
      case v
      when /\A-?\d[\d_]*(_?[iu]\d+)?\z/       then return table.named!(v =~ /([iu]\d+)\z/ ? ($1.starts_with?('i') ? "Int#{$1[1..]}" : "UInt#{$1[1..]}") : unsuffixed_int_type(v))
      when /\A-?\d[\d_]*\.\d[\d_]*(_?f32)?\z/ then return table.named!(v.ends_with?("f32") ? "Float32" : "Float64")
      when /\A:[\w?!]+\z/                     then return table.named!("Symbol")
      when "true", "false"                    then return table.named!("Bool")
      when "nil"                              then return table.named!("Nil")
      end

      return table.named!("String") if single_double_quoted?(v) || single_percent_string?(v)
      return table.named!("Symbol") if single_quoted_symbol?(v)
      return table.named!("Char") if single_char_literal?(v)
      return table.named!("Regex") if single_regex_literal?(v)

      # Fast-path type expressions cannot resolve `typeof(...)` without lowering
      # the expression body; fall back to full HIR inference (`const_expr_type`).
      return table.unknown if v.includes?("typeof")

      if v.starts_with?("uninitialized ")
        return table.virtualize(TypeExprParser.parse(v.lchop("uninitialized "), table, ns, type_params, file: file))
      end

      if v.starts_with?("[] of ")
        rest = v[6..]
        elem, pos = TypeExprParser.parse_prefix(rest, table, ns, type_params, file: file)
        return table.named!("Array", [elem]) if pos > 0 && rest[pos..].strip.empty?
        return table.unknown
      end
      if v.starts_with?("{} of ")
        rest = v[6..]
        key, pos = TypeExprParser.parse_prefix(rest, table, ns, type_params, file: file)
        return table.unknown if pos == 0
        after_key = rest[pos..].lstrip
        return table.unknown unless after_key.starts_with?("=>")
        val_rest = after_key[2..]
        val, vpos = TypeExprParser.parse_prefix(val_rest, table, ns, type_params, file: file)
        return table.named!("Hash", [key, val]) if vpos > 0 && val_rest[vpos..].strip.empty?
        return table.unknown
      end

      if call = parse_type_call(v, table, ns, type_params, file: file)
        t, method = call
        if method == "new"
          # A bare generic (`Array.new(n) { ... }`) takes its args from the
          # call, a custom `self.new` may return another type: both are
          # left to the full inference of the value.
          ty = table[t]
          bare = ty.kind.named? && ty.args.empty? && !table.def_map[ty.def_id.not_nil!].type_params.empty?
          return bare || custom_new?(table, t, v, source_loader: source_loader) ? table.unknown : t
        end
      end

      table.unknown
    end

    # Parses a standalone `Type.method(...)` call at the start of *v* using
    # `TypeExprParser.parse_prefix`, handling arbitrary nested generics and
    # rejecting chained calls or binary expressions after the call.
    private def self.parse_type_call(v : String, table : TypeTable, ns : Semantics::TypeId,
                                     type_params : Enumerable(String) = [] of String,
                                     *, file : FileId? = nil) : {TyId, String}?
      return nil unless v.starts_with?("::") || v[0]?.try(&.ascii_uppercase?)
      ty, pos = TypeExprParser.parse_prefix(v, table, ns, type_params, path_only: true, file: file)
      return nil if pos == 0 || table.unknown?(ty)
      i = pos
      while v[i]?.try(&.whitespace?)
        i += 1
      end
      return nil unless v[i]? == '.'
      name_start = i + 1
      first = v[name_start]?
      return nil unless first && (first.ascii_lowercase? || first == '_')
      j = name_start + 1
      while (c = v[j]?) && (c.ascii_alphanumeric? || c == '_')
        j += 1
      end
      j += 1 if v[j]?.try { |c| c == '?' || c == '!' }
      name = v[name_start...j]
      return nil if name == "class"
      return nil unless standalone_call_tail?(v[j..])
      {ty, name}
    end

    # Checks whether *tail* (immediately after `Type.method`) is the
    # argument/block tail of a single standalone call, rather than a chained
    # call (`.foo`, `[0]`) or binary/modifier expression (`== x`, `+ 1`).
    private def self.standalone_call_tail?(tail : String) : Bool
      return true if tail.empty?
      first = tail.byte_at(0)
      if first == '('.ord
        close = Syntax::Scan.matching_delimiter(tail, 0, '('.ord.to_u8, ')'.ord.to_u8) || return false
        after = tail.byte_slice(close + 1).lstrip
        return true if after.empty?
        return balanced_block_tail?(after)
      end
      return false unless first.chr.whitespace?
      after = tail.lstrip
      return true if after.empty?
      return true if balanced_block_tail?(after)
      b = after.byte_at(0)
      return false if b.in?('='.ord, '!'.ord, '<'.ord, '>'.ord, '+'.ord, '-'.ord, '*'.ord, '/'.ord,
                        '%'.ord, '&'.ord, '|'.ord, '^'.ord, '?'.ord, '.'.ord, '['.ord)
      return false if after.matches?(/\A(?:if|unless|rescue|and|or|as|as\?|is_a\?|responds_to\?)(?![\w?!])/)
      true
    end

    private def self.balanced_block_tail?(after : String) : Bool
      if after.byte_at(0) == '{'.ord
        close = Syntax::Scan.matching_delimiter(after, 0, '{'.ord.to_u8, '}'.ord.to_u8)
        return !!close && close == after.bytesize - 1
      end
      !!(after.matches?(/\Ado(?![\w?!])/) && after.matches?(/(?<![\w?!])end\z/))
    end

    private def self.single_double_quoted?(v : String) : Bool
      v.bytesize >= 2 && v.byte_at(0) == '"'.ord && Syntax::Scan.skip_double_quoted(v.to_slice, 0) == v.bytesize
    end

    private def self.single_quoted_symbol?(v : String) : Bool
      v.bytesize >= 3 && v.byte_at(0) == ':'.ord && v.byte_at(1) == '"'.ord && Syntax::Scan.skip_double_quoted(v.to_slice, 1) == v.bytesize
    end

    private def self.single_char_literal?(v : String) : Bool
      v.bytesize >= 3 && v.byte_at(0) == '\''.ord && Syntax::Scan.skip_char_literal(v.to_slice, 0) == v.bytesize
    end

    private def self.single_percent_string?(v : String) : Bool
      v.bytesize >= 3 && v.byte_at(0) == '%'.ord &&
        Syntax::Scan.skip_percent_literal(v.to_slice, 0, string_only: true) == v.bytesize
    end

    private def self.single_regex_literal?(v : String) : Bool
      n = v.bytesize
      return false unless n >= 3 && v.byte_at(0) == '/'.ord
      close = Syntax::Scan.skip_regex_literal(v.to_slice, 0) || return false
      j = close
      while j < n
        mb = v.byte_at(j)
        return false unless mb == 'i'.ord || mb == 'm'.ord || mb == 'x'.ord
        j += 1
      end
      true
    end

    # A `self.new` of *t* (or a superclass) that *text*'s call definitely
    # matches and that may not return a *t*: its return type is another
    # one, or its body doesn't end in `new(...)`. With argument types
    # unknown, other overloads may match (the `self.new(pull :
    # JSON::PullParser)` that `json/from_json.cr` adds to stdlib types):
    # not custom.
    private def self.custom_new?(table : TypeTable, t : TyId, text : String,
                                 *, source_loader : SourceLoader? = nil) : Bool
      cur = table[t].def_id
      map = table.def_map
      resolver = CallResolver.new(table)
      site = nil.as(CallSite?)
      while id = cur
        cur = map.superclass(id)
        (map[id].members["self.new"]? || next).each do |s|
          next unless s.item.kind.def?
          next if s.item.annotations.any?(&.includes?("Primitive"))
          site ||= value_call_site(table, text) || return false
          c = resolver.bind(MethodMatch.new(s, id, Subst::EMPTY), t, site) || next
          next unless resolver.compat(c, site, c.arg_types).compatible?
          custom = if r = s.item.signature.try(&.return_type)
                     TypeExprParser.parse(r, table, id, map[id].type_params, t, file: s.file) != t
                   else
                     !class_method_news?(s, source_loader)
                   end
          return true if custom
        end
      end
      false
    end

    # Shape of the call that *text* is (`Foo.new(1, x: 2) { }`), with the
    # literal arguments typed (`value_text_type`), the others unknown; nil
    # when it doesn't parse as one call.
    private def self.value_call_site(table : TypeTable, text : String) : CallSite?
      return nil if text.size > 512
      Syntax::Parser.with_tree("__v = (#{text})") do |tree|
        rhs = tree.root.named_child(0).try(&.field(Syntax::Field::Rhs)) || return nil
        return nil if rhs.has_error?
        body = HIR::LowerBody.lower(rhs)
        call = body.expr(body.root)
        # `(...)` lowers to a one-statement Seq.
        while call.kind.seq? && call.children.size == 1
          call = body.expr(call.children[0])
        end
        return nil unless call.kind.call?
        arg = ->(e : HIR::Expr) do
          r = e.range
          e.kind.literal? ? CallArg.new(value_text_type(tree.text.byte_slice(r.start, r.end - r.start), table, Semantics::DefMap::PROGRAM), literal: e.syntax) : CallArg.new(table.unknown)
        end
        args = [] of CallArg
        dsplat = false
        call.children.each do |c|
          e = body.expr(c)
          case e.kind
          when .splat?        then args << CallArg.new(table.unknown, splat: true)
          when .double_splat? then dsplat = true
          else                     args << arg.call(e)
          end
        end
        named = call.named_args.map { |(n, v)| {n, arg.call(body.expr(v))} }
        CallSite.new(args, named, dsplat, !call.block.nil?)
      end
    end

    private def scope_chain : Array(Semantics::TypeId)
      chain = [] of Semantics::TypeId
      cur = lookup_ns.as(Semantics::TypeId?)
      while c = cur
        chain << c
        cur = map[c].namespace
      end
      chain
    end

    # -- assignment ---------------------------------------------------------------

    private def visit_assign(e : HIR::Expr) : TyId
      target, value = e.children[0]?, e.children[1]?
      ty = value ? operand(value) : @table.unknown
      write_target(target, ty) if target
      ty
    end

    private def visit_multi_assign(e : HIR::Expr) : TyId
      n = e.target_count
      targets = e.children[0, n]
      val_count = e.children.size - n
      values = val_count > 0 ? Array(TyId).new(val_count) { |i| operand(e.children[n + i]) } : EMPTY_ARGS
      splat = targets.index { |t| @body.expr(t).kind.splat? }
      # `a, b = tuple`: the tuple's elements; `a, b = xs`: the element type.
      elems = values
      many = values.size == 1 && targets.size > 1
      if many
        if values[0] == @table.pending
          targets.each { |tgt| write_target(tgt, @table.pending) }
          return @table.pending
        end
        t = @table[values[0]]
        elems = if t.kind.tuple?
                  t.args
                elsif t.kind.union? && !t.args.empty? && t.args.all? { |m| @table[m].kind.tuple? && @table[m].args.size == @table[t.args[0]].args.size }
                  # A union of same-size tuples: per-position unions.
                  n = @table[t.args[0]].args.size
                  (0...n).map { |i| union_or_unknown(t.args.map { |m| @table[m].args[i] }) }
                end
      end
      targets.each_with_index do |tgt, i|
        ty = if es = elems
               if splat.nil?
                 es[i]? || @table.unknown
               elsif i < splat
                 es[i]? || @table.unknown
               elsif i == splat
                 # `*rest` takes what the targets around it leave: a tuple.
                 tail = targets.size - splat - 1
                 count = es.size - splat - tail
                 count >= 0 ? @table.tuple(es[splat, count]) : @table.unknown
               else
                 es[es.size - (targets.size - i)]? || @table.unknown
               end
             else
               # Not a tuple: each target is an element; `*rest` an array.
               el = element_type(values[0])
               i == splat ? (@table.named?("Array", [el]) || @table.unknown) : el
             end
        write_target(tgt, ty)
      end
      @table.tuple(values)
    end

    private def visit_op_assign(e : HIR::Expr) : TyId
      target, value = e.children[0], e.children[1]
      vt = operand(value)
      tgt = @body.expr(target)
      # Locals from the environment; `@x ||= v` from the evaluated target.
      current = tgt.kind.local_ref? ? (tgt.binding.try { |b| @env[b]? } || @table.unknown) : operand(target)
      ty = case e.name
           when "||=" then @table.unknown?(current) ? vt : join(@table.without_nil(current), vt)
           when "&&=" then join(current, vt)
           else
             # `x += 1` → return type of `x.+(1)`.
             op = e.name.try(&.rchop('=')) || "+"
             call_return(current, op, [vt], nil) || primitive_op(current, op, [vt]) || current
           end
      write_target(target, ty)
      ty
    end

    private def visit_type_decl(e : HIR::Expr) : TyId
      value = e.children[0]?.try { |c| operand(c) }
      b = e.binding
      declared = b.try { |bid| declared_local(bid) }
      # Decision 3: the value's type within the declaration (`x : Int32? =
      # nil` is Nil here); without a value, the declared type.
      ty = if declared && value
             declared_flow(declared, value)
           else
             declared || value || @table.unknown
           end
      b.try { |bid| assign(bid, ty) }
      ty
    end

    @declared_local_cache = {} of HIR::BindingId => TyId?

    # Declared type of a `x : T` local, if any.
    private def declared_local(b : HIR::BindingId) : TyId?
      bd = @body.binding(b)
      return nil unless bd.kind.type_decl?
      r = bd.restriction || return nil
      if (decl = @body.type_decl_expr(b)) && !decl.type_ofs.empty?
        # Its `type_declaration` expr carries the `typeof`s of the type text,
        # which may converge across worklist iterations.
        t = parse_type(r, decl)
        return @table.unknown?(t) ? nil : @table.virtualize(t)
      end
      @declared_local_cache.fetch(b) do
        t = parse_type(r)
        @declared_local_cache[b] = @table.unknown?(t) ? nil : @table.virtualize(t)
      end
    end

    # Assigning *value* to a local declared *declared*: the value's members
    # that fit (autocast literals take the declared type); the declared
    # type when nothing fits or the value is unknown.
    private def declared_flow(declared : TyId, value : TyId) : TyId
      return declared if @table.unknown?(value)
      kept = @table.members(value).select { |m| subtype?(m, declared) }
      kept.size == @table.members(value).size ? @table.union(kept) : declared
    end

    private def write_target(target : HIR::ExprId, ty : TyId) : Nil
      t = @body.expr(target)
      if t.kind.splat? && (inner = t.children[0]?)
        @types[target] = ty
        return write_target(inner, ty)
      end
      @types[target] = ty
      if (b = t.binding) && t.kind.local_ref?
        # A local declared `x : T` stays within T on later assignments.
        if declared = declared_local(b)
          ty = declared_flow(declared, ty)
        end
        assign(b, ty)
      end
    end

    # -- narrowing ----------------------------------------------------------------

    # Local binding referenced by a simple receiver/subject expression:
    # `x`, `(x = expr)`, or a single-element parenthesised sequence (matching
    # Crystal's `MainVisitor#get_expression_var`).
    private def expr_local_binding(id : HIR::ExprId) : HIR::BindingId?
      e = @body.expr(id)
      case e.kind
      when .local_ref?
        e.binding
      when .assign?
        (tgt = e.children[0]?) && @body.expr(tgt).kind.local_ref? ? @body.expr(tgt).binding : nil
      when .seq?
        e.children.size == 1 ? expr_local_binding(e.children[0]) : nil
      else
        nil
      end
    end

    # Narrowing facts for a condition on simple locals: `x` (truthy → not
    # nil, falsy → its Nil/Bool part), `x.nil?`, `x.is_a?(T)`, `!cond`,
    # `a && b`, `a || b`, `x = v`. Reads *env* (default `@env`, the state
    # at the end of the condition's block) and threads sequential narrowings
    # through compound `&&` / `||` conditions so later terms refine rather
    # than overwrite earlier ones.
    private def narrowing(cond : HIR::ExprId, truthy : Bool, env : Env = @env) : Hash(HIR::BindingId, TyId)
      e = @body.expr(cond)
      result = {} of HIR::BindingId => TyId
      case e.kind
      when .local_ref?
        if (b = e.binding) && (t = env[b]?) && !@table.unknown?(t)
          if truthy
            result[b] = @table.without_nil(t)
          else
            falsy = @table.members(t).select { |m| @table.nil_type?(m) || bool?(m) }
            result[b] = @table.union(falsy) unless falsy.empty?
          end
        end
      when .not?
        e.children[0]?.try { |c| result.merge!(narrowing(c, !truthy, env)) }
      when .and?
        if truthy
          cur = env
          e.children.each do |c|
            sub = narrowing(c, true, cur)
            next if sub.empty?
            cur = cur.dup if cur.same?(env)
            sub.each do |k, v|
              result[k] = v
              cur[k] = v
            end
          end
        end
      when .or?
        unless truthy
          cur = env
          e.children.each do |c|
            sub = narrowing(c, false, cur)
            next if sub.empty?
            cur = cur.dup if cur.same?(env)
            sub.each do |k, v|
              result[k] = v
              cur[k] = v
            end
          end
        end
      when .seq?
        e.children.last?.try { |c| result.merge!(narrowing(c, truthy, env)) }
      when .assign?
        # `if x = foo`: x is truthy in the then-branch.
        if truthy && (tgt = e.children[0]?) && (b = @body.expr(tgt).binding) && (t = env[b]?) && !@table.unknown?(t)
          result[b] = @table.without_nil(t)
        end
      when .call?
        if (r = e.receiver) && @body.expr(r).kind.self?
          cur_self = env[SELF_BINDING]? || @ctx.self_type
          unless @table.unknown?(cur_self)
            case e.name
            when "is_a?"
              if tt = e.type_text
                target = parse_type(tt, e)
                unless @table.unknown?(target)
                  result[SELF_BINDING] = truthy ? narrow_self_to(cur_self, target) : exclude(cur_self, target)
                end
              end
            end
          end
        elsif (r = e.receiver) && (b = expr_local_binding(r)) && (t = env[b]?)
          case e.name
          when "nil?"
            result[b] = truthy ? @table.named!("Nil") : @table.without_nil(t)
          when "is_a?"
            if tt = e.type_text
              target = parse_type(tt, e)
              result[b] = truthy ? narrow_to(t, target) : exclude(t, target) unless @table.unknown?(target)
            end
          when "responds_to?"
            # `x.responds_to?(:m)`: the members that have a method `m`.
            if (arg = e.children[0]?) && (sym = symbol_text(arg))
              (rn = responds_narrowing(t, sym, truthy)) && (result[b] = rn)
            end
          end
        end
      end
      result
    end

    # Narrows `self` under `self.is_a?(target)`: if `self` is a concrete class
    # and `target` is a module, prefer any concrete descendants of `self` that
    # include `target` (preserving both `self`'s and `target`'s methods); else
    # fall back to `narrow_to(cur_self, target)`.
    private def narrow_self_to(cur_self : TyId, target : TyId) : TyId
      st = @table[cur_self]
      tt = @table[target]
      if st.kind.named? && tt.kind.named? && (sid = st.def_id) && (tid = tt.def_id) &&
         !map[sid].kind.module? && map[tid].kind.module? && !map.ancestors(sid).includes?(tid)
        impls = [] of TyId
        map.descendants(sid).each do |d|
          if map.ancestors(d).includes?(tid)
            impls << @table.virtualize(@table.named(d, @table.owner_type_params(d)))
            break if impls.size > 16
          end
        end
        return @table.union(impls) unless impls.empty?
      end
      narrow_to(cur_self, target)
    end

    # Proven `responds_to?(:m)` capabilities established on the edge where
    # *cond* evaluates to *truthy*.
    private def responds_facts(cond : HIR::ExprId, truthy : Bool) : RespondsEnv
      e = @body.expr(cond)
      case e.kind
      when .not?
        e.children[0]?.try { |c| responds_facts(c, !truthy) } || EMPTY_RESPONDS
      when .and?
        return EMPTY_RESPONDS unless truthy
        result = EMPTY_RESPONDS
        e.children.each { |c| result = merge_responds(result, responds_facts(c, true)) }
        result
      when .or?
        return EMPTY_RESPONDS if truthy
        result = EMPTY_RESPONDS
        e.children.each { |c| result = merge_responds(result, responds_facts(c, false)) }
        result
      when .seq?
        e.children.last?.try { |c| responds_facts(c, truthy) } || EMPTY_RESPONDS
      when .call?
        return EMPTY_RESPONDS unless truthy && e.name == "responds_to?"
        if (r = e.receiver) && (b = expr_local_binding(r)) && (arg = e.children[0]?) && (sym = symbol_text(arg)) && !sym.empty?
          {b => Set{sym}}
        else
          EMPTY_RESPONDS
        end
      else
        EMPTY_RESPONDS
      end
    end

    # Locals that *cond* tests by truthiness (`x`, `x = v`, through `!`,
    # `&&`, `||`).
    private def truthy_locals(cond : HIR::ExprId) : Array(HIR::BindingId)
      e = @body.expr(cond)
      case e.kind
      when .local_ref? then e.binding.try { |b| [b] } || [] of HIR::BindingId
      when .assign?    then e.children[0]?.try { |t| @body.expr(t).binding }.try { |b| [b] } || [] of HIR::BindingId
      when .not?, .and?, .or?, .seq?
        e.children.flat_map { |c| truthy_locals(c) }
      else [] of HIR::BindingId
      end
    end

    # `:foo` / `:"foo="` as cooked during HIR lowering.
    private def symbol_text(id : HIR::ExprId) : String?
      e = @body.expr(id)
      return nil unless e.kind.literal? && e.syntax.symbol_node?
      e.text
    end

    # Members of *t* that respond (truthy) / don't respond to *name*; nil
    # when unknown members make the split unsure.
    private def responds_narrowing(t : TyId, name : String, truthy : Bool) : TyId?
      return nil if @table.unknown?(t)
      yes = [] of TyId
      no = [] of TyId
      @table.members(t).each do |m|
        case member_responds_to?(m, name)
        when true  then yes << m
        when false then no << m
        when nil
          yes << m
          no << m
        end
      end
      kept = truthy ? yes : no
      kept.empty? ? nil : @table.union(kept)
    end

    # Three-valued check for `x.responds_to?(:name)` on one union member:
    # - `true`  : definitely defines a `def` named *name* (or primitive op)
    # - `false` : definitely does not
    # - `nil`   : open receiver (`TypeParam`, `Metaclass(TypeParam)`,
    #             `Object`/`Reference`/`Value`/`Struct`, abstract class,
    #             module, or base class with a descendant defining *name*)
    #             whose runtime value may or may not respond to *name*.
    private def member_responds_to?(m : TyId, name : String) : Bool?
      t = @table[m]
      case t.kind
      when .type_param?
        groups = method_groups(m, name)
        groups.any? { |(_, ms)| ms.any?(&.site.item.kind.def?) } ? true : nil
      when .metaclass?
        inner = @table[t.args[0]]
        if inner.kind.type_param?
          groups = method_groups(m, name)
          return groups.any? { |(_, ms)| ms.any?(&.site.item.kind.def?) } ? true : nil
        end
        groups = method_groups(m, name)
        return true if groups.any? { |(_, ms)| ms.any?(&.site.item.kind.def?) }
        if inner.kind.named? && (def_id = inner.def_id)
          return nil if open_responds_type?(def_id)
        end
        false
      when .named?
        def_id = t.def_id.not_nil!
        if s = @summaries
          s.note_call_name(name)
          s.note_call_name("initialize") if name == "new"
        end
        if map.lookup_member(def_id, name).any?(&.item.kind.def?) || !primitive_op(m, name, [] of TyId).nil?
          return true
        end
        return nil if open_responds_type?(def_id)
        if !map.subtypes(def_id).empty? &&
           map.descendants(def_id).any? { |d| map.lookup_member(d, name).any?(&.item.kind.def?) }
          return nil
        end
        false
      else
        groups = method_groups(m, name)
        groups.any? { |(_, ms)| ms.any?(&.site.item.kind.def?) } || !primitive_op(m, name, [] of TyId).nil?
      end
    end

    private def open_responds_type?(def_id : Semantics::TypeId) : Bool
      info = map[def_id]
      return true if info.kind.module? || map.abstract?(def_id)
      info.full_name.in?("Object", "Reference", "Value", "Struct")
    end

    private def narrow_to(current : TyId, target : TyId) : TyId
      return @table.pending if current == @table.pending
      vtarget = @table.virtualize(target)
      return vtarget if @table.unknown?(current)
      kept = @table.members(current).select { |m| subtype?(m, target) }
      return @table.union(kept) unless kept.empty?
      possible = @table.members(vtarget).select { |tm| may_intersect?(current, tm) }
      possible.empty? ? @table.no_return : @table.union(possible)
    end

    # Conservative check for whether a runtime value of type *a* could satisfy
    # `is_a?(b)`. Returns false only when both sides are provably disjoint
    # (e.g. `Int32` vs `Float32` / `Float64`, or unrelated non-module classes/structs).
    private def may_intersect?(a : TyId, b : TyId) : Bool
      return true if a == b || @table.unknown?(a) || @table.unknown?(b)
      ta, tb = @table[a], @table[b]
      return ta.args.any? { |m| may_intersect?(m, b) } if ta.kind.union?
      return tb.args.any? { |m| may_intersect?(a, m) } if tb.kind.union?
      return true if ta.kind.type_param? || tb.kind.type_param?
      return false if ta.kind.no_return? || tb.kind.no_return?
      if ta.kind.metaclass? || tb.kind.metaclass?
        return may_intersect?(ta.args[0], tb.args[0]) if ta.kind.metaclass? && tb.kind.metaclass?
        other = ta.kind.metaclass? ? tb : ta
        return false unless other.kind.named?
        oid = other.def_id.not_nil!
        return true if map[oid].kind.module?
        cls = map.lookup_path("::Class")
        return cls ? map.ancestors(cls).includes?(oid) : true
      end
      if ta.kind.named_tuple? && tb.kind.named_tuple?
        return false unless ta.names.size == tb.names.size
        return ta.names.each_with_index.all? do |name, i|
          j = tb.names.index(name)
          j ? may_intersect?(ta.args[i], tb.args[j]) : false
        end
      end
      if (ta.kind.tuple? && tb.kind.tuple?) || (ta.kind.proc? && tb.kind.proc?)
        return false unless ta.args.size == tb.args.size
        return ta.args.zip(tb.args).all? { |x, y| may_intersect?(x, y) }
      end
      aid = ta.kind.named? ? ta.def_id : Types.structural_def(map, ta)
      bid = tb.kind.named? ? tb.def_id : Types.structural_def(map, tb)
      return true unless aid && bid
      ka, kb = map[aid].kind, map[bid].kind
      return true if ka.module? || kb.module? || ka.type_def? || kb.type_def?
      if aid == bid
        return true if ta.args.empty? || tb.args.empty? || ta.args.size != tb.args.size
        return ta.args.zip(tb.args).all? { |x, y| may_intersect?(x, y) }
      end
      map.ancestors(aid).includes?(bid) || map.ancestors(bid).includes?(aid)
    end

    private def exclude(current : TyId, target : TyId) : TyId
      return current if @table.unknown?(current)
      rest = @table.members(current).reject { |m| subtype?(m, target) }
      rest.empty? ? current : @table.union(rest)
    end

    # Nominal subtyping via DefMap ancestors (generic args ignored).
    def subtype?(a : TyId, b : TyId) : Bool
      Infer.subtype?(@table, a, b)
    end

    def self.subtype?(table : TypeTable, a : TyId, b : TyId) : Bool
      return true if a == b
      ta, tb = table[a], table[b]
      return table.members(b).any? { |m| subtype?(table, a, m) } if tb.kind.union?
      return false unless ta.kind.named? && tb.kind.named?
      return ta.args.empty? || tb.args.empty? || ta.args == tb.args if ta.def_id == tb.def_id
      table.def_map.ancestors(ta.def_id.not_nil!).includes?(tb.def_id.not_nil!)
    end

    # Whether every member of *a* fits *b* (a union body against a wider
    # annotation: `def f : Number; rand < 0.5 ? 1 : 1.0; end`).
    private def subtypes?(a : TyId, b : TyId) : Bool
      Infer.subtypes?(@table, a, b)
    end

    protected def self.subtypes?(table : TypeTable, a : TyId, b : TyId) : Bool
      table.members(a).all? { |m| subtype?(table, m, b) }
    end

    # Whether a member of *t* names a generic type without its arguments
    # (a bare `Hash` for `Hash(K, V)`, from `@raw.as?(Hash)`). `subtype?`
    # ignores generic args, so such a type would wrongly pass the return
    # narrowing check.
    private def bare_generic?(t : TyId) : Bool
      Infer.bare_generic?(@table, t)
    end

    protected def self.bare_generic?(table : TypeTable, t : TyId) : Bool
      map = table.def_map
      table.members(t).any? do |m|
        ty = table[m]
        ty.kind.named? && ty.args.empty? && (id = ty.def_id) && !map[id].type_params.empty?
      end
    end

    private def bool?(t : TyId) : Bool
      ty = @table[t]
      ty.kind.named? && map[ty.def_id.not_nil!].full_name == "Bool"
    end

    private def eval_proc(e : HIR::Expr) : TyId
      blk = e.children[0]?.try { |c| @body.expr(c) } || return @table.unknown
      # A declared return (`-> : Int32 | String { 1 }`) is the proc's type.
      ret = e.type_text.try { |t| parse_type(t, e) } || @types[blk.id]? || @table.unknown
      params = block_args(blk).map { |b| @body.binding(b).restriction.try { |r| @table.virtualize(parse_type(r, e)) } || @table.unknown }
      @table.proc(params, ret)
    end

    # Entering a closure body (block params) or a rescue clause.
    private def enter(id : HIR::ExprId) : Nil
      e = @body.expr(id)
      if e.kind.rescue?
        e.binding.try { |b| assign(b, @table.virtualize(e.type_text.try { |t| parse_type(t) } || @table.named!("Exception"))) }
        return
      end
      own = own_scope?(e)
      if own
        # Locals first assigned inside the block are fresh per iteration.
        @env.reject! { |k, _| k_in_scope?(k, e.scope) }
      end
      owner = cfg.closure_owner[id]?.try { |o| @body.expr(o) }
      args = block_args(e)
      unpacked = args.any? { |b| !@body.binding(b).unpack_path.nil? }
      top_arity = if unpacked
                    args.max_of { |b| @body.binding(b).unpack_path.try(&.first?) || 0 } + 1
                  else
                    args.size
                  end
      param_types = owner && owner.kind.call? ? closure_param_types(owner, top_arity) : [] of TyId
      if owner && owner.kind.call? && (ws = with_self_of(owner))
        @block_self[id] = ws
      end
      if e.syntax.implicit_object_call?
        @implicit_args[id] = param_types[0]? || @table.unknown
      end
      if unpacked
        single_tuple_unpack = param_types.size == 1 && top_arity > 1
        args.each do |b|
          binding = @body.binding(b)
          r = binding.restriction
          assign(b, if r
            @table.virtualize(parse_type(r, owner))
          elsif path = binding.unpack_path
            base = if single_tuple_unpack
                     unpack_tuple_elem(param_types[0], path[0])
                   else
                     param_types[path[0]]? || @table.unknown
                   end
            t = base
            path[1..].each do |idx|
              t = unpack_tuple_elem(t, idx)
            end
            t
          else
            @table.unknown
          end)
        end
        return
      end
      splat_at = args.index { |b| @body.binding(b).splat? }
      args.each_with_index do |b, i|
        binding = @body.binding(b)
        r = binding.restriction
        assign(b, if r
          @table.virtualize(parse_type(r, owner))
        elsif binding.splat?
          # `|*args|` collects the arguments up to the bindings after it
          # (`|*a, b|`: `a` stops before `b`, which takes the last one).
          stop = param_types.size - (args.size - i - 1)
          @table.tuple(stop > i ? param_types[i...stop] : [] of TyId)
        elsif splat_at && splat_at < i
          # A binding after the splat counts from the end.
          idx = param_types.size - (args.size - i)
          idx >= i ? param_types[idx]? || @table.unknown : @table.unknown
        else
          param_types[i]? || @table.unknown
        end)
      end
    end

    private def unpack_tuple_elem(t : TyId, idx : Int32) : TyId
      return @table.unknown if @table.unknown?(t) || t == @table.pending
      parts = [] of TyId
      @table.each_member(t) do |m|
        mt = @table[m]
        if mt.kind.tuple?
          parts << (mt.args[idx]? || @table.unknown)
        else
          return @table.unknown
        end
      end
      union_or_unknown(parts)
    end

    private def k_in_scope?(b : HIR::BindingId, scope : HIR::ScopeId) : Bool
      return false if b.value < 0
      sid = @body.binding(b).scope.as(HIR::ScopeId?)
      while s = sid
        return true if s == scope
        sid = @body.scope(s).parent
      end
      false
    end

    # Blocks from `do |x| ... end` / `{ ... }` / proc literals open a scope
    # covering exactly the block; `&.foo` / `&block` arguments do not.
    private def own_scope?(blk : HIR::Expr) : Bool
      blk.scope.value != 0 && @body.scope(blk.scope).range == blk.range && @body.scope(blk.scope).kind.block?
    end

    # Types of the values one `yield` yields, `*xs` expanded over the
    # positions (one unknown position when the tuple is unknown).
    private def yield_arg_types(e : HIR::Expr) : Array(TyId)
      ts = [] of TyId
      e.children.each do |c|
        x = @body.expr(c)
        if x.kind.splat?
          st = x.children[0]?.try { |v| operand(v) }
          if st && @table[st].kind.tuple?
            ts.concat(@table[st].args)
          else
            ts << (st || @table.unknown)
          end
        else
          ts << operand(c)
        end
      end
      ts
    end

    # Value a call's block produces: its body's value, or for `&proc` /
    # `&->foo` the proc's return type.
    private def block_value(b : HIR::ExprId) : TyId?
      t = @types[b]? || return nil
      return t unless @body.expr(b).syntax.block_argument?
      pt = @table[t]
      pt.kind.proc? ? pt.args.last : @table.unknown
    end

    # Block arg types for a call's block.
    private def closure_param_types(call : HIR::Expr, arity : Int32) : Array(TyId)
      name = call.name || return [] of TyId
      recv_t = call.receiver.try { |r| operand(r) }
      return [] of TyId if name.in?("as", "as?")
      return [@table.without_nil(recv_t)] if name == "try" && recv_t
      # The block's value from the previous closure iteration feeds yield
      # summaries whose arguments depend on it (`reduce(memo) { |acc, x| }`).
      block_ret = call.block.try { |b| block_value(b) }
      static_res = resolve_call(call)
      full_recv = recv_t || implicit_receiver(call) || implicit_self(call)
      res = runtime_dispatch_resolution(call, full_recv, name, static_res)
      # Multiple viable targets (union dispatch, ambiguous overloads, or
      # truncated union combinations): conservatively join every defensible
      # candidate's block param row rather than silently taking the first
      # candidate. When some candidates are definite (`Compatible`) and others
      # are only `Unknown` (without combo truncation), join the definite ones.
      if res.candidates.size > 1
        cands = if !res.uncertainty.combo_truncation?
                  definite = res.candidates.select(&.compat.compatible?)
                  definite.empty? ? res.candidates : definite
                else
                  res.candidates
                end
        rows = cands.map { |c| unpack(block_types_for([c], block_ret), arity) }
        return join_block_rows(rows)
      end
      # An abstract def without a block restriction gives the block args
      # of its concrete implementations.
      if res.candidates.size == 1 && abstract_without_block_restriction?(res.candidates[0]) &&
         (rows = descendant_block_rows(res.candidates[0], block_ret, arity))
        return join_block_rows(rows)
      end
      unpack(block_types_for(res.candidates, block_ret), arity)
    end

    # Per-position join of the block arg rows of several dispatch targets:
    # empty when any target gives no types.
    private def join_block_rows(rows : Array(Array(TyId))) : Array(TyId)
      return [] of TyId if rows.any?(&.empty?)
      n = rows.map(&.size).max? || 0
      (0...n).map { |i| union_or_unknown(rows.map { |r| r[i]? || @table.unknown }) }
    end

    # The candidate is an abstract def that says nothing about the block's
    # arguments (`abstract def each(&)` or no block parameter).
    private def abstract_without_block_restriction?(c : CallCandidate) : Bool
      sig = c.match.site.item.signature || return false
      return false unless sig.is_abstract
      bp = sig.params.find(&.kind.block?)
      bp.nil? || bp.restriction.nil?
    end

    # One row per concrete descendant's implementation, bound like
    # `virtual_return`; nil over MAX_VIRTUAL of them.
    private def descendant_block_rows(c : CallCandidate, block_ret : TyId?, arity : Int32) : Array(Array(TyId))?
      recv = @table[c.self_type]
      return nil unless recv.kind.named?
      name = c.match.site.item.name
      rows = [] of Array(TyId)
      map.descendants(recv.def_id.not_nil!).each do |d|
        next if map.abstract?(d)
        site = map.lookup_member(d, name).find { |s| s.item.kind.def? && !s.item.signature.try(&.is_abstract) } || next
        site_owner = owner_of(d, site)
        sub = @table.named(d, @table.owner_type_params(d))
        cand = resolver.bind(MethodMatch.new(site, site_owner, generic_bindings_for(d, EMPTY_ARGS, site_owner)), sub,
          CallSite.new(c.matched_arg_types[0, c.arg_params.size].map { |t| CallArg.new(t) }, [] of {String, CallArg}, false, !block_ret.nil?)) || next
        rows << unpack(block_types_for([cand], block_ret), arity)
        return nil if rows.size > MAX_VIRTUAL
      end
      rows
    end

    # One tuple yielded to `|k, v|` unpacks into the block's bindings.
    private def unpack(ts : Array(TyId), arity : Int32) : Array(TyId)
      ts.size == 1 && arity > 1 && @table[ts[0]].kind.tuple? ? @table[ts[0]].args : ts
    end

    private def parse_type(text : String, e : HIR::Expr? = nil) : TyId
      t = TypeExprParser.parse(text, @table, lookup_ns, @ctx.scope(@table), self_for(@ctx.self_type), typeofs: typeof_map(e), file: @file)
      Subst.apply(@table, t, self_receiver_bindings)
    end

    # `typeof(...)` slices of *e*'s type text to their instance types
    # (`typeof` value exprs are metaclasses), keyed by source text.
    private def typeof_map(e : HIR::Expr?) : Hash(String, TyId)?
      src = @source || return nil
      ofs = e.try(&.type_ofs) || return nil
      return nil if ofs.empty?
      map = {} of String => TyId
      ofs.each do |t|
        r = @body.expr(t).range
        map[src.byte_slice(r.start, r.size)] = instance_of(operand(t))
      end
      map
    end
  end
end
