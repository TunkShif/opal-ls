module Opal::Types
  class Infer
    # `A | B` on types (`Class.|`, whose body is `typeof(...)`): the
    # metaclass of the union.
    private def type_union_op(recv : TyId, name : String, args : Array(TyId)) : TyId?
      return nil unless name == "|" && args.size == 1
      a, b = @table[recv], @table[args[0]]
      return nil unless a.kind.metaclass? && b.kind.metaclass?
      @table.metaclass(@table.union([a.args[0], b.args[0]]))
    end

    # Methods the compiler defines without source: `Proc#call` (and `#[]`), `#arity`,
    # `T.allocate` on class/struct metaclasses.
    # (Enum member predicates are items: `Items::Lower#enum_predicates`.)
    private def generated_method(recv : TyId, name : String, args : Array(TyId)) : TyId?
      t = @table[recv]
      if t.kind.metaclass? && name == "allocate" && args.empty?
        inst = @table[t.args[0]]
        if inst.kind.named? && (d = inst.def_id) && (map[d].kind.class? || map[d].kind.struct?)
          return t.args[0]
        end
      end
      # A `lib` typedef answers them through its target: `type Cb =
      # Int32 -> Void` is `Proc(Int32, Void)`, so `cb.call` types like a
      # proc call.
      if name.in?("call", "arity") && t.kind.named? && (d = t.def_id) && (target = typedef_target(d))
        t = @table[target]
      end
      if t.kind.proc? && name.in?("call", "[]")
        return t.args.last
      end
      if t.kind.proc? && name == "arity"
        return @table.named!("Int32")
      end
      nil
    end

    # A `lib` typedef's target as a `Ty` (`type Cb = Int32 -> Void` →
    # `Int32 -> Void`); chained typedefs keep walking (`type Sem2 =
    # Sem`). The superclass ref text is parsed rather than
    # `DefMap#superclass` so generic arguments survive. Nil for a
    # non-typedef.
    private def typedef_target(id : Semantics::TypeId, depth = 0) : TyId?
      return nil unless depth < 4 && map[id].kind.type_def?
      ref = map[id].superclass_refs.first? || return nil
      text, site = ref
      ns = map[id].namespace || Semantics::DefMap::PROGRAM
      target = TypeExprParser.parse(text, @table, ns, file: site.file)
      t = @table[target]
      if t.kind.named? && (d = t.def_id)
        typedef_target(d, depth + 1) || target
      else
        target
      end
    end

    private def structural_literal_index(e : HIR::Expr, recv : TyId, name : String) : TyId?
      return nil unless e.children.size == 1 && e.block.nil? && name.in?("[]", "[]?", "at")
      t = @table[recv]
      if t.kind.union? && t.args.all? { |m| k = @table[m].kind; k.tuple? || k.named_tuple? }
        parts = t.args.map { |m| structural_literal_index(e, m, name).as(TyId?) || return nil }
        return union_or_unknown(parts)
      end
      arg = @body.expr(e.children[0])
      return nil unless arg.kind.literal?
      case t.kind
      when .tuple?
        if arg.syntax.integer? && (i = arg.text.try(&.to_i?))
          i += t.args.size if i < 0
          return t.args[i]? || (name == "[]?" ? nil_t : @table.no_return)
        end
      when .named_tuple?
        if name != "at" && (arg.syntax.symbol_node? || arg.syntax.string_node?) && (key = arg.text)
          if i = t.names.index(key)
            return t.args[i]
          end
          return name == "[]?" ? nil_t : @table.no_return
        end
      end
      nil
    end

    # Stdlib methods whose result type the compiler computes from macros or
    # literal arguments, which summaries cannot see: `Tuple#[]` and
    # `NamedTuple#[]` by literal index or key, `sum`, `flatten`, `zip`.
    # Only applied to stdlib receivers.
    private def contract(e : HIR::Expr, recv : TyId, name : String, args : Array(TyId), block_ret : TyId?) : TyId?
      t = @table[recv]
      # A union of (named) tuples answers per member, joined: unions of
      # tuples stay unions, and indexing gives the per-position union.
      if t.kind.union? && t.args.all? { |m| k = @table[m].kind; k.tuple? || k.named_tuple? }
        parts = t.args.map { |m| contract(e, m, name, args, block_ret).as(TyId?) || return nil }
        return union_or_unknown(parts)
      end
      case t.kind
      when .tuple?
        if args.empty? && e.block.nil?
          case name
          when "size"  then return @table.named!("Int32")
          when "first" then return t.args[0] unless t.args.empty?
          when "last"  then return t.args.last unless t.args.empty?
          end
        end
        # `t[0]` with a literal index: that element (the compiler types
        # tuple indexing by literal per element).
        if name.in?("[]", "[]?", "at") && e.children.size == 1
          arg = @body.expr(e.children[0])
          if arg.kind.literal? && arg.syntax.integer? && (i = arg.text.try(&.to_i?))
            i += t.args.size if i < 0
            if el = t.args[i]?
              return el
            end
            return name == "[]?" ? nil_t : @table.no_return
          end
          return union_or_unknown(t.args) if name == "[]"
        end
      when .named_tuple?
        if args.empty? && e.block.nil?
          case name
          when "size"   then return @table.named!("Int32")
          when "keys"   then return @table.tuple(Array.new(t.args.size) { @table.named!("Symbol") })
          when "values" then return @table.tuple(t.args)
          end
        end
        # `nt[:x]` / `nt["x"]` with a literal key.
        if name.in?("[]", "[]?") && e.children.size == 1
          arg = @body.expr(e.children[0])
          if arg.kind.literal? && (arg.syntax.symbol_node? || arg.syntax.string_node?) && (key = arg.text)
            if i = t.names.index(key)
              return t.args[i]
            end
            return name == "[]?" ? nil_t : @table.no_return
          end
        end
      when .named?
        owner = map[t.def_id.not_nil!].full_name
        elem = enumerable_element(recv)
        case name
        when "sum", "product"
          # `sum` / `sum(&)`: element (or block) type; `sum(initial)`: initial.
          return args[0] if args.size == 1 && !@table.unknown?(args[0])
          return block_ret if block_ret && !@table.unknown?(block_ret)
          return elem if elem && args.empty? && !partially_unknown?(elem)
        when "flatten"
          if owner == "Array" && elem
            return @table.named!("Array", [flatten_element(elem)])
          end
        when "zip"
          if elem && !args.empty? && e.block.nil?
            others = args.map { |a| enumerable_element(a) || @table.unknown }
            return @table.named!("Array", [@table.tuple([elem] + others)])
          end
        end
      end
      nil
    end

    # Unknown, or a generic whose args are unknown (`Array(?)`).
    private def partially_unknown?(t : TyId) : Bool
      return true if @table.unknown?(t)
      ty = @table[t]
      ty.kind.named? && ty.args.any? { |a| @table.unknown?(a) }
    end

    private def stdlib_candidates?(res : CallResolution) : Bool
      return true if res.candidates.empty? && res.family.empty?
      (res.candidates.empty? ? res.family : res.matches).all? do |m|
        STDLIB_OWNERS.includes?(map[m.owner].full_name)
      end
    end

    STDLIB_OWNERS = %w(Tuple NamedTuple Array Hash Enumerable Indexable Iterable Iterator Set Deque Slice StaticArray)

    # Element type of nested arrays, flattened (`Array(Array(Int32) | Int32)`
    # → Int32).
    private def flatten_element(t : TyId, depth = 0) : TyId
      return t if depth > 4
      parts = @table.members(t).map do |m|
        mt = @table[m]
        if mt.kind.named? && map[mt.def_id.not_nil!].full_name == "Array" && mt.args.size == 1
          flatten_element(mt.args[0], depth + 1)
        else
          m
        end
      end
      union_or_unknown(parts)
    end

    INT_TYPES   = %w(Int8 Int16 Int32 Int64 Int128 UInt8 UInt16 UInt32 UInt64 UInt128)
    FLOAT_TYPES = %w(Float32 Float64)
    ARITH       = %w(+ - * &+ &- &*)
    INT_ONLY    = %w(| & ^ unsafe_shl unsafe_shr unsafe_div unsafe_mod)
    COMPARE     = %w(== != < <= > >=)
    COMPARISONS = %w(== != === < <= > >=)
    CONVERSIONS = {"to_i" => "Int32", "to_u" => "UInt32", "to_f" => "Float64"}

    # Number primitives the stdlib declares in `{% for %}` loops
    # (primitives.cr), which the item tree cannot see: binary operators
    # between number types and `to_*` conversions. Unknown argument types
    # stay unknown (Int32 - Float64 is Float64).
    private def primitive_op(recv : TyId, name : String, args : Array(TyId)) : TyId?
      rn = number_name(recv) || return nil
      if args.empty?
        target = CONVERSIONS[name.rchop('!')]? || begin
          suffix = name.rchop('!').lchop?("to_") || return nil
          case suffix
          when /\Ai(\d+)\z/ then "Int#{$1}"
          when /\Au(\d+)\z/ then "UInt#{$1}"
          when /\Af(\d+)\z/ then "Float#{$1}"
          end
        end
        return target.try { |t| (INT_TYPES + FLOAT_TYPES).includes?(t) ? @table.named?(t) : nil }
      end
      return nil unless args.size == 1
      return @table.named!("Bool") if COMPARE.includes?(name)
      r_int = INT_TYPES.includes?(rn)
      an = number_name(args[0])
      if an.nil?
        return nil unless @table.unknown?(args[0])
        # Unknown argument: integer `&+`-style ops and bit ops always return
        # self; `+` does too unless the argument is a float, which is rare
        # enough in integer code that the compiler-like answer is `self`.
        # Floats return self for every arithmetic op.
        return recv if (r_int && (ARITH.includes?(name) || INT_ONLY.includes?(name))) || (!r_int && ARITH.includes?(name) && !name.starts_with?('&'))
        return nil
      end
      a_int = INT_TYPES.includes?(an)
      if ARITH.includes?(name)
        return recv if r_int && a_int
        return recv if !r_int && !name.starts_with?('&')
        return args[0] if r_int && !a_int && !name.starts_with?('&')
      end
      return recv if INT_ONLY.includes?(name) && r_int && a_int
      case name
      when "/"
        # Int / Int is Float64; otherwise the wider float involved.
        return @table.named!("Float64") if r_int && a_int
        return @table.named!(rn == "Float64" || an == "Float64" ? "Float64" : "Float32")
      when "//"
        return recv
      when "%", "remainder"
        return recv unless r_int && !a_int
      when "<=>"
        # Floats can be NaN.
        return r_int && a_int ? @table.named!("Int32") : @table.nilable(@table.named!("Int32"))
      end
      nil
    end

    private def number_name(t : TyId) : String?
      ty = @table[t]
      return nil unless ty.kind.named?
      id = ty.def_id.not_nil!
      # A typedef (`type SemT = Int`) is a number of its target's kind.
      4.times do
        break unless map[id].kind.type_def?
        id = map.superclass(id) || return nil
      end
      n = map[id].full_name
      INT_TYPES.includes?(n) || FLOAT_TYPES.includes?(n) ? n : nil
    end

    # Type from the built-in rules (number operators, `Proc#call`) when
    # the call has no candidate from source. Compiler
    # facts (the stdlib export) give these methods as candidates with no
    # body and often no return type: the rules still type them (`1 + x`
    # with `x` unknown is Int32, not the union of every overload's
    # return).
    private def builtin_return(res : CallResolution, recv : TyId, name : String, args : Array(TyId)) : TyId?
      return nil unless res.candidates.all? { |c| c.match.site.item.origin.compiler? || c.match.site.item.origin.macro? }
      primitive_op(recv, name, args) || generated_method(recv, name, args)
    end

    private def element_type(t : TyId) : TyId
      ty = @table[t]
      ty.kind.named? && ty.args.size == 1 ? ty.args[0] : @table.unknown
    end
  end
end
