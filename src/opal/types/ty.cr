require "../semantics/def_map"

module Opal::Types
  # Interned type handle. Equal types share one id within a `TypeTable`.
  record TyId, value : Int32

  enum TyKind
    Unknown # nothing known (open)
    Named   # a DefMap type, optionally with generic args
    Union
    Tuple
    NamedTuple
    Proc
    Metaclass # `Foo.class`, the type of the constant `Foo`
    TypeParam # unresolved generic parameter `T` inside its owner
    NoReturn
    # A value not computed yet (fixed-point seed: a recursive call's result,
    # a summary's `yield`). Vanishes from unions like NoReturn but does not
    # end control flow; standing alone it reads as unknown.
    Pending
    # `Void` (built into the compiler; only meaningful in C bindings and
    # `Pointer(Void)`).
    Void
    # Compile-time integer generic argument (e.g. `4` in `StaticArray(Int32, 4)`).
    Number
  end

  # Shared empty arrays for immutable `Ty` fields so bare types avoid heap
  # allocations on construction and interning lookups.
  EMPTY_ARGS  = [] of TyId
  EMPTY_NAMES = [] of String

  # Structural type. Generic args, union members, tuple elements, and proc
  # params+return all live in `args`; named tuple keys in `names`.
  struct Ty
    getter kind : TyKind
    getter def_id : Semantics::TypeId?
    getter args : Array(TyId)
    getter names : Array(String)
    # TypeParam name.
    getter param : String?
    # Method-level `forall` scope (`site.item.object_id`); 0 for type-level
    # params (identified by `def_id`) and non-TypeParam types.
    getter def_scope : UInt64
    # Integer value for `TyKind::Number`; 0 for all other kinds.
    getter number : Int64
    getter virtual : Bool

    def initialize(@kind, @def_id = nil, @args = EMPTY_ARGS, @names = EMPTY_NAMES, @param = nil, @def_scope = 0_u64, @number = 0_i64, @virtual = false)
    end
  end

  # Interns types and formats them. One table per DefMap generation.
  class TypeTable
    # Maximum structural nesting depth for generic/container type arguments
    # (`Named`, `Tuple`, `NamedTuple`, `Proc`, nested `Metaclass`). Deeper
    # arguments are widened to `Unknown` while preserving outer container
    # shapes so polymorphic recursion turns into an immediate SCC cycle.
    MAX_TYPE_DEPTH = 6

    getter def_map : Semantics::DefMap
    @types = [] of Ty
    @depths = [] of Int32
    @ids = {} of Ty => TyId
    @bare_named = {} of Semantics::TypeId => TyId
    @top_level_named = {} of String => TyId?
    @nil_def_id : Semantics::TypeId? = nil

    getter unknown : TyId
    getter no_return : TyId
    getter pending : TyId
    getter void : TyId
    getter nil_ty : TyId

    def initialize(@def_map)
      @unknown = intern(Ty.new(TyKind::Unknown))
      @no_return = intern(Ty.new(TyKind::NoReturn))
      @pending = intern(Ty.new(TyKind::Pending))
      @void = intern(Ty.new(TyKind::Void))
      @nil_def_id = @def_map.lookup_path("Nil", Semantics::DefMap::PROGRAM)
      @nil_ty = @nil_def_id.try { |d| named(d) } || @unknown
    end

    def [](id : TyId) : Ty
      @types[id.value]
    end

    def size : Int32
      @types.size
    end

    def depth_of(id : TyId) : Int32
      @depths[id.value]
    end

    def intern(ty : Ty) : TyId
      @ids[ty] ||= begin
        @types << ty
        @depths << compute_depth(ty)
        TyId.new(@types.size - 1)
      end
    end

    private def compute_depth(ty : Ty) : Int32
      case ty.kind
      when .union?
        ty.args.max_of? { |a| @depths[a.value] } || 0
      when .metaclass?
        inner = ty.args[0]
        base = @depths[inner.value]
        @types[inner.value].kind.metaclass? ? base + 1 : base
      when .named?, .tuple?, .named_tuple?, .proc?
        return 0 if ty.args.empty?
        1 + (ty.args.max_of? { |a| @depths[a.value] } || 0)
      else
        0
      end
    end

    private def truncate_depth(id : TyId, max_depth : Int32) : TyId
      return id if @depths[id.value] <= max_depth
      return @unknown if max_depth <= 0
      t = self[id]
      case t.kind
      when .union?
        union(t.args.map { |a| truncate_depth(a, max_depth) })
      when .metaclass?
        inner = t.args[0]
        next_max = self[inner].kind.metaclass? ? max_depth - 1 : max_depth
        metaclass(truncate_depth(inner, next_max))
      when .named?
        return id if t.args.empty?
        named(t.def_id.not_nil!, t.args.map { |a| truncate_depth(a, max_depth - 1) }, virtual: t.virtual)
      when .tuple?
        tuple(t.args.map { |a| truncate_depth(a, max_depth - 1) })
      when .named_tuple?
        named_tuple(t.names, t.args.map { |a| truncate_depth(a, max_depth - 1) })
      when .proc?
        mapped = t.args.map { |a| truncate_depth(a, max_depth - 1) }
        proc(mapped[0...-1], mapped.last)
      else
        id
      end
    end

    private def cap_args(args : Array(TyId)) : Array(TyId)
      return args if args.empty? || args.all? { |a| @depths[a.value] < MAX_TYPE_DEPTH }
      args.map { |a| truncate_depth(a, MAX_TYPE_DEPTH - 1) }
    end

    def named(def_id : Semantics::TypeId, args = EMPTY_ARGS, *, virtual = false) : TyId
      if args.empty? && !virtual
        return @bare_named[def_id] ||= intern(Ty.new(TyKind::Named, def_id, EMPTY_ARGS))
      end
      intern(Ty.new(TyKind::Named, def_id, cap_args(virtualize_args(args)), virtual: virtual))
    end

    # Crystal always virtualizes generic type arguments of nominal generic
    # types (`Array(A)`, `Hash(K, A)`, `Box(A)`, etc.).
    private def virtualize_args(args : Array(TyId)) : Array(TyId)
      return args if args.empty? || args.all? { |a| virtualize(a) == a }
      args.map { |a| virtualize(a) }
    end

    # A restriction admits descendants, while a constructor produces an
    # exact instance. Keep that distinction on the inner type of Foo.class.
    def virtualize(id : TyId) : TyId
      t = self[id]
      case t.kind
      when .named?
        d = t.def_id.not_nil!
        return id if t.virtual || !class_or_struct?(d)
        return id if !@def_map.abstract?(d) && (@def_map[d].kind.struct? || @def_map.subtypes(d).empty?)
        named(d, t.args, virtual: true)
      when .metaclass?
        inner = t.args.first
        v = virtualize(inner)
        v == inner ? id : metaclass(v)
      when .union?
        return id if t.args.all? { |m| virtualize(m) == m }
        union(t.args.map { |m| virtualize(m) })
      else
        id
      end
    end

    # Looks a stdlib/top-level type up by name (`String`, `Int32`, `Nil`).
    def named?(name : String, args = EMPTY_ARGS) : TyId?
      if args.empty?
        return @top_level_named.fetch(name) do
          @top_level_named[name] = @def_map.lookup_path(name, Semantics::DefMap::PROGRAM).try { |d| named(d) }
        end
      end
      @def_map.lookup_path(name, Semantics::DefMap::PROGRAM).try { |d| named(d, args) }
    end

    def named!(name : String, args = EMPTY_ARGS) : TyId
      named?(name, args) || @unknown
    end

    @aliases = {} of Semantics::TypeId => TyId
    @generic_bindings_cache = {} of {Semantics::TypeId, Array(TyId)} => {Hash(TyId, TyId), Hash(Semantics::TypeId, Array(TyId))}
    @class_generic_bindings_cache = {} of {Semantics::TypeId, Array(TyId)} => Hash(Semantics::TypeId, Array(TyId))

    # Expansion of an alias, computed once; while computing (recursive
    # aliases) the alias stays a nominal type.
    def alias_target(id : Semantics::TypeId, & : -> TyId) : TyId
      if t = @aliases[id]?
        return t
      end
      @aliases[id] = named(id)
      @aliases[id] = yield
    end

    def metaclass(instance : TyId) : TyId
      if self[instance].kind.metaclass? && @depths[instance.value] >= MAX_TYPE_DEPTH
        instance = truncate_depth(instance, MAX_TYPE_DEPTH - 1)
      end
      intern(Ty.new(TyKind::Metaclass, args: [instance]))
    end

    def number(value : Int64) : TyId
      intern(Ty.new(TyKind::Number, number: value))
    end

    def type_param(name : String, owner : Semantics::TypeId? = nil, def_scope : UInt64 = 0_u64) : TyId
      intern(Ty.new(TyKind::TypeParam, def_id: owner, param: name, def_scope: def_scope))
    end

    # TypeParam TyIds for *owner*'s own type parameters in declaration order.
    def owner_type_params(owner : Semantics::TypeId) : Array(TyId)
      @def_map[owner].type_params.map { |p| type_param(p, owner) }
    end

    # Builds a `name => scoped TypeParam TyId` map for *owner*'s own type
    # parameters plus optional `forall` free vars scoped to *def_scope*.
    # `Tuple` and `NamedTuple` have a compiler-intrinsic `T` type parameter
    # (not declared in source) that shadows any included module's `T`
    # (such as `Comparable(Tuple)`).
    def param_scope(owner : Semantics::TypeId?, free_vars : Enumerable(String)? = nil, def_scope : UInt64 = 0_u64) : Hash(String, TyId)
      scope = {} of String => TyId
      if owner && owner != Semantics::DefMap::PROGRAM
        info = @def_map[owner]
        info.type_params.each { |p| scope[p] = type_param(p, owner) }
        if info.type_params.empty? && info.full_name.in?("Tuple", "NamedTuple")
          scope["T"] = type_param("T", owner)
        end
      end
      free_vars.try &.each { |p| scope[p] = type_param(p, nil, def_scope) }
      scope
    end

    def tuple(elems : Array(TyId)) : TyId
      intern(Ty.new(TyKind::Tuple, args: cap_args(elems)))
    end

    def named_tuple(names : Array(String), elems : Array(TyId)) : TyId
      intern(Ty.new(TyKind::NamedTuple, args: cap_args(elems), names: names))
    end

    def proc(params : Array(TyId), ret : TyId) : TyId
      args = params.map { |p| virtualize(p) }
      args << virtualize(ret)
      intern(Ty.new(TyKind::Proc, args: cap_args(args)))
    end

    # Flattened, deduplicated union without ancestor or tuple merging, sorted
    # alphabetically with `Nil` last (used when rebinding macro-level unions).
    def raw_union(members : Enumerable(TyId)) : TyId
      flat = [] of TyId
      saw_pending = false
      members.each do |m|
        t = self[m]
        case t.kind
        when .union?     then t.args.each { |a| flat << a unless flat.includes?(a) }
        when .no_return? then next
        when .pending?   then saw_pending = true; next
        when .unknown?   then return @unknown
        else                  flat << m unless flat.includes?(m)
        end
      end
      return saw_pending ? @pending : @no_return if flat.empty?
      return flat.first if flat.size == 1
      flat.sort_by! { |id| {nil_type?(id) ? 1 : 0, to_s(id)} }
      intern(Ty.new(TyKind::Union, args: flat))
    end

    # Fast two-member union without allocating an intermediate input array.
    def union(a : TyId, b : TyId) : TyId
      return a if a == b
      ka = self[a].kind
      kb = self[b].kind
      return @unknown if ka.unknown? || kb.unknown?
      return b if ka.no_return?
      return a if kb.no_return?
      return b if ka.pending?
      return a if kb.pending?
      union({a, b})
    end

    # Flattened, deduplicated, ordered union. Unknown absorbs everything
    # (an unknown member means we cannot list the alternatives), NoReturn
    # disappears, and Pending disappears against concrete members while
    # staying Pending when alone or combined only with NoReturn.
    def union(members : Enumerable(TyId)) : TyId
      flat = [] of TyId
      saw_pending = false
      members.each do |m|
        t = self[m]
        case t.kind
        when .union?     then t.args.each { |a| flat << a unless flat.includes?(a) }
        when .no_return? then next
        when .pending?   then saw_pending = true; next
        when .unknown?   then return @unknown
        else                  flat << m unless flat.includes?(m)
        end
      end
      return saw_pending ? @pending : @no_return if flat.empty?
      return flat.first if flat.size == 1
      flat.sort_by! { |id| {nil_type?(id) ? 1 : 0, id.value} }
      flat = merge_tuples(flat)
      flat = merge_ancestors(flat)
      return flat.first if flat.size == 1
      flat.sort_by! { |id| {nil_type?(id) ? 1 : 0, id.value} }
      intern(Ty.new(TyKind::Union, args: flat))
    end

    # Compiler's `type_combine`: a member merges into the first earlier
    # member whose least common ancestor is a virtual root (`Foo | Bar` →
    # `Base`). One pass, no re-merge afterwards.
    private def merge_ancestors(members : Array(TyId)) : Array(TyId)
      return members if members.count { |m| mergeable?(self[m]) } < 2
      combined = [members[0]]
      (1...members.size).each do |idx|
        t2 = members[idx]
        merged = false
        combined.each_with_index do |t1, i|
          if (l = lca(t1, t2)) && (virtual_root?(l) || covers_virtual?(t1, l) || covers_virtual?(t2, l))
            combined[i] = virtualize(l)
            merged = true
            break
          end
        end
        combined << t2 unless merged
      end
      combined
    end

    # Number itself covers Float64, even though two numeric siblings
    # deliberately remain a union.
    private def covers_virtual?(member : TyId, ancestor : TyId) : Bool
      t = self[member]
      t = self[t.args.first] if t.kind.metaclass?
      t.virtual && virtualize(ancestor) == member
    end

    # Can take part in ancestor merging: a named class, struct or module,
    # or the metaclass of a named class or struct.
    private def mergeable?(t : Ty) : Bool
      return mergeable_named?(t) if t.kind.named?
      t.kind.metaclass? && (inner = self[t.args[0]]).kind.named? && class_or_struct?(inner.def_id)
    end

    private def mergeable_named?(t : Ty) : Bool
      t.kind.named? && !!(k = t.def_id) && (class_or_struct?(k) || @def_map[k].kind.module?)
    end

    private def class_or_struct?(def_id : Semantics::TypeId?) : Bool
      !!(def_id && {Semantics::TypeKind::Class, Semantics::TypeKind::Struct}.includes?(@def_map[def_id].kind))
    end

    # The compiler's `virtual_root?`: every class but Object, Reference,
    # Value, Struct, Number, Int and Float (for metaclasses, the instance).
    private def virtual_root?(id : TyId) : Bool
      t = self[id]
      t = self[t.args[0]] if t.kind.metaclass?
      return false unless t.kind.named?
      !@def_map[t.def_id.not_nil!].full_name.in?("Object", "Reference", "Value", "Struct", "Number", "Int", "Float")
    end

    @lca_cache = {} of {TyId, TyId} => TyId?

    # Least common ancestor of two types, or nil when they have none or
    # cannot merge (different shapes, module only shared, enum, ...).
    def lca(a : TyId, b : TyId) : TyId?
      key = {a, b}
      @lca_cache.fetch(key) do
        @lca_cache[key] = compute_lca(a, b)
      end
    end

    private def compute_lca(a : TyId, b : TyId) : TyId?
      ta, tb = self[a], self[b]
      if ta.kind.metaclass? && tb.kind.metaclass?
        ia, ib = self[ta.args[0]], self[tb.args[0]]
        return nil unless class_or_struct?(ia.def_id) && class_or_struct?(ib.def_id)
        inner = lca_named(ta.args[0], tb.args[0])
        return inner && metaclass(inner)
      end
      return nil unless mergeable_named?(ta) && mergeable_named?(tb)
      lca_named(a, b)
    end

    # lca of two named types: the module when one is a module type of the
    # other, else the nearest common instantiated superclass.
    private def lca_named(a : TyId, b : TyId) : TyId?
      ta, tb = self[a], self[b]
      da, db = ta.def_id.not_nil!, tb.def_id.not_nil!
      ka, kb = @def_map[da].kind, @def_map[db].kind
      if ka.module? || kb.module?
        # One member IS the module; two types sharing an included module
        # do not merge (their superclass chains only meet at Reference).
        # For a generic module instance (`Enumerable(String)`), only merge
        # when the other type actually implements that instantiation (mirroring
        # Crystal's `Type.least_common_ancestor` / `implements?`), so e.g.
        # `Hash(String, TyId) | Enumerable(String)` stays a union.
        return a if ka.module? && implements_module?(db, tb.args, da, ta.args)
        return b if kb.module? && implements_module?(da, ta.args, db, tb.args)
        return nil
      end
      achain = instantiated_chain(da, ta.args)
      bchain = instantiated_chain(db, tb.args).to_set
      achain.each do |(d, args)|
        return named(d, args) if bchain.includes?({d, args})
      end
      nil
    end

    private def implements_module?(
      sub_id : Semantics::TypeId,
      sub_args : Array(TyId),
      mod_id : Semantics::TypeId,
      mod_args : Array(TyId),
    ) : Bool
      return false unless @def_map.ancestors(sub_id).includes?(mod_id)
      return true if mod_args.empty?
      m_params = @def_map[mod_id].type_params
      return false unless m_params.size == mod_args.size
      gb = generic_bindings_for(sub_id, sub_args, mod_id)
      m_params.each_with_index.all? do |tp_name, i|
        gb[type_param(tp_name, mod_id)]? == mod_args[i]
      end
    end

    # The type and its superclasses as (def_id, concrete args) pairs,
    # each superclass's params instantiated from the subclass's.
    private def instantiated_chain(def_id : Semantics::TypeId, args : Array(TyId)) : Array({Semantics::TypeId, Array(TyId)})
      chain = [{def_id, args}]
      seen = Set{def_id}
      cur_id, cur_args = def_id, args
      # Cyclic superclasses (half-typed code) end the chain.
      while (sup = @def_map.superclass(cur_id)) && seen.add?(sup)
        sup_args = superclass_args(cur_id, cur_args, sup) || @def_map[sup].type_params.map { unknown }
        chain << {sup, sup_args}
        cur_id, cur_args = sup, sup_args
      end
      chain
    end

    # Args the superclass declaration gives *sup*'s params, in terms of
    # *def_id*'s args (`G1(Int32) < G(T)` → `[Int32]`).
    private def superclass_args(def_id : Semantics::TypeId, args : Array(TyId), sup : Semantics::TypeId) : Array(TyId)?
      info = @def_map[def_id]
      bindings = generic_bindings(def_id, args)
      scope = param_scope(def_id)
      info.superclass_refs.each do |(text, site)|
        p = TypeExprParser.parse(text, self, info.namespace || Semantics::DefMap::PROGRAM, scope, file: site.file)
        pt = self[p]
        next unless pt.kind.named? && pt.def_id == sup
        return pt.args.map { |a| Subst.apply(self, a, bindings) }
      end
      nil
    end

    # Generic params of *def_id* bound to *args* (`Array(T)` + `[String]`
    # → T = String), plus bindings inherited transitively through
    # superclasses and includes (`UserQuery < User::BaseQuery` →
    # `include Avram::Queryable(User)` → `include Enumerable(T)` → T = User).
    def generic_bindings(def_id : Semantics::TypeId, args : Array(TyId)) : Hash(TyId, TyId)
      cached_generic_bindings(def_id, args)[0]
    end

    # Generic bindings specific to *ancestor* as inherited by *def_id*(*args*),
    # scoped strictly to *ancestor*'s own hierarchy (never leaking child or
    # sibling mixin bindings into *ancestor*).
    def generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(TyId, TyId)
      return cached_generic_bindings(def_id, args)[0] if ancestor == def_id
      _, anc_args = cached_generic_bindings(def_id, args)
      if a_args = anc_args[ancestor]?
        return cached_generic_bindings(ancestor, a_args)[0]
      end
      Subst::EMPTY
    end

    # Generic bindings specific to *ancestor* for metaclass dispatch on
    # *def_id*(*args*), walking `superclass_chain` and `extend_refs` (plus
    # each extended module's `include_refs`) without polluting instance bindings.
    def class_generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(TyId, TyId)
      anc_args = cached_class_generic_bindings(def_id, args)
      if a_args = anc_args[ancestor]?
        return cached_generic_bindings(ancestor, a_args)[0]
      end
      Subst::EMPTY
    end

    private def cached_class_generic_bindings(
      def_id : Semantics::TypeId,
      args : Array(TyId),
    ) : Hash(Semantics::TypeId, Array(TyId))
      key = {def_id, args}
      if cached = @class_generic_bindings_cache[key]?
        return cached
      end
      _, base_anc_args = cached_generic_bindings(def_id, args)
      ext_anc_args = {} of Semantics::TypeId => Array(TyId)
      visited = Set(Semantics::TypeId).new
      dummy_flat = {} of TyId => TyId
      instantiated_chain(def_id, args).each do |(tid, targs)|
        info = @def_map[tid]
        local = {} of TyId => TyId
        scope = {} of String => TyId
        info.type_params.each_with_index do |p, i|
          tp = type_param(p, tid)
          scope[p] = tp
          local[tp] = targs[i]? || unknown
        end
        ns = info.namespace || Semantics::DefMap::PROGRAM
        self_t = named(tid, targs)
        info.extend_refs.reverse_each do |(text, site, resolved)|
          parent = if text == "self"
                     {tid, targs}
                   elsif text.includes?('(')
                     resolve_generic_ref(text, tid, ns, scope, local, self_type: self_t, file: site.file)
                   elsif resolved
                     {resolved, EMPTY_ARGS}
                   else
                     resolve_generic_ref(text, tid, ns, scope, local, self_type: self_t, file: site.file)
                   end
          walk_generic_bindings(parent[0], parent[1], visited, dummy_flat, ext_anc_args) if parent
        end
      end
      # Extended modules take precedence over instance-side entries when a
      # module is both included and extended with different type args;
      # superclass chain entries remain available for `def self.x` methods.
      result = base_anc_args.dup
      ext_anc_args.each { |k, v| result[k] = v }
      @class_generic_bindings_cache[key] = result
    end

    private def cached_generic_bindings(
      def_id : Semantics::TypeId,
      args : Array(TyId),
    ) : {Hash(TyId, TyId), Hash(Semantics::TypeId, Array(TyId))}
      key = {def_id, args}
      if cached = @generic_bindings_cache[key]?
        return cached
      end
      flat = {} of TyId => TyId
      anc_args = {} of Semantics::TypeId => Array(TyId)
      visited = Set(Semantics::TypeId).new
      walk_generic_bindings(def_id, args, visited, flat, anc_args)
      @generic_bindings_cache[key] = {flat, anc_args}
    end

    private def walk_generic_bindings(
      cur_id : Semantics::TypeId,
      cur_args : Array(TyId),
      visited : Set(Semantics::TypeId),
      flat : Hash(TyId, TyId),
      anc_args : Hash(Semantics::TypeId, Array(TyId)),
    ) : Nil
      return unless visited.add?(cur_id)
      anc_args[cur_id] = cur_args
      info = @def_map[cur_id]
      local = {} of TyId => TyId
      scope = {} of String => TyId
      info.type_params.each_with_index do |p, i|
        tp = type_param(p, cur_id)
        val = cur_args[i]? || unknown
        scope[p] = tp
        local[tp] = val
        flat[tp] = val unless flat.has_key?(tp)
      end

      ns = info.namespace || Semantics::DefMap::PROGRAM
      info.include_refs.reverse_each do |(text, site)|
        if parent = resolve_generic_ref(text, cur_id, ns, scope, local, file: site.file)
          walk_generic_bindings(parent[0], parent[1], visited, flat, anc_args)
        end
      end
      info.superclass_refs.each do |(text, site)|
        if parent = resolve_generic_ref(text, ns, ns, scope, local, file: site.file)
          walk_generic_bindings(parent[0], parent[1], visited, flat, anc_args)
        end
      end
    end

    private def resolve_generic_ref(
      text : String,
      primary_ns : Semantics::TypeId,
      fallback_ns : Semantics::TypeId,
      type_params : Hash(String, TyId),
      local : Hash(TyId, TyId),
      *,
      self_type : TyId? = nil,
      file : FileId? = nil,
    ) : {Semantics::TypeId, Array(TyId)}?
      if text.includes?('(')
        pattern = TypeExprParser.parse(text, self, primary_ns, type_params, self_type, file: file)
        pt = self[pattern]
        if (!pt.kind.named? || pt.def_id.nil?) && primary_ns != fallback_ns
          pattern = TypeExprParser.parse(text, self, fallback_ns, type_params, self_type, file: file)
          pt = self[pattern]
        end
        return nil unless pt.kind.named? && (tid = pt.def_id)
        mapped = pt.args.map { |a| Subst.apply(self, a, local) }
        {tid, mapped}
      else
        tid = @def_map.lookup_path(text, primary_ns, file: file) ||
              (primary_ns != fallback_ns ? @def_map.lookup_path(text, fallback_ns, file: file) : nil) ||
              return nil
        {tid, [] of TyId}
      end
    end

    # Same-size tuples merge element by element and same-key named tuples
    # merge element by key, as the compiler does (`{1, "a"} | {1, true}`
    # is `Tuple(Int32, Bool | String)`). *members* is id-sorted; the merged
    # tuple takes the place of its group's first member, so a named
    # tuple's keys keep that member's order.
    private def merge_tuples(members : Array(TyId)) : Array(TyId)
      return members if members.count { |m| k = self[m].kind; k.tuple? || k.named_tuple? } < 2
      tuples = Hash(Int32, Array(TyId)).new
      named = Hash(Array(String), Array(TyId)).new
      members.each do |m|
        t = self[m]
        if t.kind.tuple?
          (tuples[t.args.size] ||= [] of TyId) << m
        elsif t.kind.named_tuple?
          (named[t.names.sort] ||= [] of TyId) << m
        end
      end
      merged = {} of TyId => TyId
      drop = Set(TyId).new
      tuples.each_value do |g|
        next if g.size < 2
        arity = self[g[0]].args.size
        merged[g[0]] = tuple((0...arity).map { |i| union(g.map { |m| self[m].args[i] }) })
        (1...g.size).each { |i| drop << g[i] }
      end
      named.each_value do |g|
        next if g.size < 2
        order = self[g[0]].names
        merged[g[0]] = named_tuple(order, order.map do |k|
          union(g.map { |m| t = self[m]; t.args[t.names.index!(k)] })
        end)
        (1...g.size).each { |i| drop << g[i] }
      end
      return members if merged.empty?
      members.compact_map { |m| drop.includes?(m) ? nil : (merged[m]? || m) }
    end

    def nilable(id : TyId) : TyId
      union(id, @nil_ty)
    end

    def unknown?(id : TyId) : Bool
      k = self[id].kind
      k.unknown? || k.pending?
    end

    def nil_type?(id : TyId) : Bool
      return false unless nil_id = @nil_def_id
      t = self[id]
      t.kind.named? && t.def_id == nil_id
    end

    # Union members, or the type itself.
    def members(id : TyId) : Array(TyId)
      t = self[id]
      t.kind.union? ? t.args : [id]
    end

    def member_count(id : TyId) : Int32
      t = self[id]
      t.kind.union? ? t.args.size : 1
    end

    def each_member(id : TyId, & : TyId ->) : Nil
      t = self[id]
      if t.kind.union?
        t.args.each { |m| yield m }
      else
        yield id
      end
    end

    # Removes `Nil` from a union (for `not_nil!`, `x.try`, `if x`).
    def without_nil(id : TyId) : TyId
      t = self[id]
      unless t.kind.union?
        return nil_type?(id) ? @no_return : id
      end
      return id unless t.args.any? { |m| nil_type?(m) }
      if t.args.size == 2
        return nil_type?(t.args[0]) ? t.args[1] : t.args[0]
      end
      union(t.args.reject { |m| nil_type?(m) })
    end

    # Formats like the compiler: `Array(String)`, `Int32 | Nil` → `Int32?`.
    def to_s(id : TyId, io : IO) : Nil
      t = self[id]
      case t.kind
      in .unknown?    then io << '?'
      in .no_return?  then io << "NoReturn"
      in .void?       then io << "Void"
      in .pending?    then io << '?'
      in .type_param? then io << t.param
      in .number?     then io << t.number
      in .named?
        io << @def_map[t.def_id.not_nil!].full_name
        unless t.args.empty?
          io << '('
          t.args.each_with_index { |a, i| io << ", " if i > 0; to_s(a, io) }
          io << ')'
        end
      in .union?
        if t.args.size == 2
          if nil_type?(t.args[1])
            to_s(t.args[0], io)
            io << '?'
            return
          elsif nil_type?(t.args[0])
            to_s(t.args[1], io)
            io << '?'
            return
          end
        end
        t.args.each_with_index { |a, i| io << " | " if i > 0; to_s(a, io) }
      in .tuple?
        io << "Tuple("
        t.args.each_with_index { |a, i| io << ", " if i > 0; to_s(a, io) }
        io << ')'
      in .named_tuple?
        io << "NamedTuple("
        t.args.each_with_index do |a, i|
          io << ", " if i > 0
          TypeTable.write_named_key(t.names[i], io)
          io << ": "
          to_s(a, io)
        end
        io << ')'
      in .proc?
        io << "Proc("
        t.args.each_with_index do |a, i|
          io << ", " if i > 0
          # A union arg is parenthesised; a nilable union spells all of
          # `X | Nil`, not `X?`.
          if self[a].kind.union?
            io << '('
            self[a].args.each_with_index { |m, j| io << " | " if j > 0; to_s(m, io) }
            io << ')'
          else
            to_s(a, io)
          end
        end
        io << ')'
      in .metaclass?
        inner = self[t.args[0]]
        paren = inner.kind.union?
        io << '(' if paren
        to_s(t.args[0], io)
        io << ')' if paren
        io << ".class"
      end
    end

    # `a` bare, `"a b"` quoted: the key characters Crystal writes unquoted.
    def self.write_named_key(name : String, io : IO) : Nil
      if name.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
        io << name
      else
        name.inspect(io)
      end
    end

    def to_s(id : TyId) : String
      String.build { |io| to_s(id, io) }
    end
  end
end
