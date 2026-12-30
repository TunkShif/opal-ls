# `Macros::TypeRef` over (TypeTable, DefMap, TyId): the compiler's
# `TypeNode` receiver for `@type` and `resolve` inside macro expansion
# (issue #25, stage 3).
#
# Deviations from the compiler, accepted for T1: reflection sees the
# whole program, not what was declared so far; constants read
# declaration-time accumulated values (and any expression-macro
# mutations stay local to one expansion); `class_vars` stays
# unsupported; `<`/`<=`/`>`/`>=` fail on non-named types (type params)
# instead of the compiler's implements?.
require "../semantics/decl_host"
require "./infer"

module Opal
  module Types
    module ConstantStager
      abstract def staged_constants : Hash({Semantics::TypeId, String}, Macros::Value)
    end

    class MacroTypeRef < Macros::TypeRef
      alias V = Macros::Value
      alias TId = Types::TyId
      alias IvarTyper = (Semantics::TypeId, String) -> Types::TyId

      protected getter ty : TId

      # *node_loader* loads the CST node for a site (defs, constants, ivars):
      # `Typing#def_node` in the server, a test loader in specs.
      def initialize(@table : Types::TypeTable, @def_map : Semantics::DefMap,
                     @node_loader : Semantics::Site -> Syntax::Node?, ty : TId,
                     *,
                     @file_path : FileId -> String? = ->(_f : FileId) { nil.as(String?) },
                     @ivar_typer : IvarTyper? = nil)
        @ty = MacroTypeRef.normalize(@table, @def_map, ty)
      end

      # The compiler's uninstantiated generic carries its type vars
      # (`Slice` the generic prints `Slice(T)` and `Slice == Slice(T)`):
      # a `named` type without args on a generic def gets its params.
      def self.normalize(table : Types::TypeTable, def_map : Semantics::DefMap, ty : TId) : TId
        t = table[ty]
        return ty unless t.kind.named? && t.args.empty?
        if (id = t.def_id) && !(params = def_map[id].type_params).empty?
          table.named(id, table.owner_type_params(id))
        else
          ty
        end
      end

      private def info : Semantics::TypeInfo?
        @table[@ty].def_id.try { |d| @def_map[d] }
      end

      def to_s(io : IO) : Nil
        if @table[@ty].def_id == Semantics::DefMap::PROGRAM
          io << "main"
        else
          @table.to_s(@ty, io)
        end
      end

      def ==(other : Macros::TypeRef) : Bool
        other.is_a?(MacroTypeRef) && other.ty == @ty
      end

      def call(method : String, args : Array(V), named : Array(Macros::NamedV),
               block : Macros::CallBlock?, interp : Macros::Interpreter) : V?
        case method
        when "name"
          Macros::MacroIdV.new(type_name(named_bool(named, "generic_args", default: true)))
        when "<", "<=", ">", ">="
          other = type_arg(args.first?) || return nil
          compare_subtype(other, method)
        when "type_vars"
          type_vars
        when "instance_vars"
          instance_vars
        when "instance"
          tv = @table[@ty]
          tref(tv.kind.metaclass? ? tv.args[0] : @ty)
        when "class"
          tref(@table.metaclass(@ty))
        when "abstract?"
          id = def_id
          Macros::BoolV.new(!!id && @def_map.abstract?(id))
        when "class?"  then kind_pred(&.class?)
        when "struct?" then kind_pred(&.struct?)
        when "module?" then kind_pred(&.module?)
        when "enum?"   then kind_pred(&.enum?)
        when "private?"
          Macros::BoolV.new(!!(id = def_id) && @def_map[id].private_type?)
        when "generic?"
          Macros::BoolV.new(!!info && !info.not_nil!.type_params.empty?)
        when "union?"
          Macros::BoolV.new(@table[@ty].kind.union?)
        when "nilable?"
          Macros::BoolV.new(nilable_ty?(@ty))
        when "union_types"
          t = @table[@ty]
          if t.kind.union?
            Macros::ArrV.new(t.args.map { |a| tref(a).as(V) })
          else
            Macros::ArrV.new([tref(@ty).as(V)])
          end
        when "superclass"
          id = def_id || return nil
          sup = @def_map.superclass(id)
          sup ? tref(bare(sup)) : Macros::NilV.new
        when "ancestors"
          id = def_id || return nil
          Macros::ArrV.new(@def_map.ancestors(id).reject { |a| a == id }.map { |a| tref(bare(a)).as(V) })
        when "has_method?"
          name = name_arg(args.first?) || return nil
          Macros::BoolV.new(!member_sites(name, method: true).empty?)
        when "has_constant?"
          name = name_arg(args.first?) || return nil
          Macros::BoolV.new(!member_sites(name, method: false).empty?)
        when "methods", "all_methods"
          Macros::ArrV.new(method_sites(method == "all_methods").compact_map { |s| def_value(s).as(V?) })
        when "constants"
          Macros::ArrV.new(constant_sites.map { |s| Macros::MacroIdV.new(s.item.name).as(V) }.uniq(&.to_s))
        when "constant"
          name = name_arg(args.first?) || return nil
          id = def_id || return Macros::NilV.new
          staged = (h = interp.host).is_a?(ConstantStager) ? h.staged_constants : nil
          if site = @def_map.direct_constant_site(id, name)
            committed = @def_map.constant_values[{id, name}]?
            val_node = committed ? nil : @node_loader.call(site).try { |n| MacroTypeRef.constant_value_node(n) }
            val = MacroTypeRef.stage_constant(id, name, site, committed, val_node, @table, @def_map, @node_loader, staged, file_path: @file_path, ivar_typer: @ivar_typer)
            case val
            when Macros::Value then val
            when Syntax::Node  then interp.convert(val)
            else                    Macros::NilV.new
            end
          elsif child_id = @def_map[id].types[name]?
            tref(bare(child_id))
          else
            Macros::NilV.new
          end
        when "subclasses", "all_subclasses"
          Macros::ArrV.new(subclass_ids(all: method == "all_subclasses").map { |s| tref(bare(s)).as(V) })
        when "includers", "all_includers"
          Macros::ArrV.new(includer_ids(all: method == "all_includers").map { |s| tref(bare(s)).as(V) })
        when "annotation"
          t = type_arg(args.first?) || return nil
          (a = annotation_nodes(t).first?) ? Macros::NodeV.new(a, "Annotation") : Macros::NilV.new
        when "annotations"
          anns = if a = args.first?
                   (t = type_arg(a)) ? annotation_nodes(t) : return nil
                 else
                   annotation_nodes
                 end
          Macros::ArrV.new(anns.map { |a| Macros::NodeV.new(a, "Annotation").as(V) })
        when "size" then tuple_size
        when "keys" then tuple_keys
        when "[]"   then tuple_index(args.first?)
        else             nil
        end
      end

      # Resolves *text* (a path or generic text like `Foo(T)`) from
      # *scope_t*: explicit generic/free-var *bindings* first, then compiler-
      # injected `T` on `Tuple`/`NamedTuple`, then the scope's type parameters
      # (a bound `T` in `Slice(UInt8)` gives `UInt8`, an unbound one the type
      # param), then `TypeExprParser`/`DefMap#lookup_path` with the scope's
      # namespace chain (and optional *owner_ns* fallback for module defs); a
      # constant gives its value node; nothing found gives nil.
      def self.resolve(table : Types::TypeTable, def_map : Semantics::DefMap,
                       node_loader : Semantics::Site -> Syntax::Node?,
                       text : String, scope_t : TId,
                       *,
                       owner_ns : Semantics::TypeId? = nil,
                       bindings : Hash(String, TId)? = nil,
                       staged : Hash({Semantics::TypeId, String}, Macros::Value)? = nil,
                       file_path : FileId -> String? = ->(_f : FileId) { nil.as(String?) },
                       file : FileId? = nil,
                       ivar_typer : IvarTyper? = nil) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
        if text == "T"
          st = table[scope_t]
          owner_name = owner_ns.try { |ns| def_map[ns].full_name }
          if st.kind.tuple? && (owner_name.nil? || owner_name == "Tuple")
            return nil if st.args.any? { |a| deep_unknown?(table, a) }
            return Macros::TupV.new(
              st.args.map { |a| Macros::TypeNodeV.new(new(table, def_map, node_loader, a, file_path: file_path, ivar_typer: ivar_typer)).as(Macros::Value) }
            )
          elsif st.kind.named_tuple? && (owner_name.nil? || owner_name == "NamedTuple")
            return nil if st.args.any? { |a| deep_unknown?(table, a) }
            return Macros::NTupV.new(
              st.names.zip(st.args).map { |n, a| Macros::NamedV.new(n, Macros::TypeNodeV.new(new(table, def_map, node_loader, a, file_path: file_path, ivar_typer: ivar_typer))) }
            )
          end
        end

        if bindings && !bindings.empty?
          if bound_ty = bindings[text]?
            return nil if deep_unknown?(table, bound_ty)
            return number_or_ref(table, def_map, node_loader, bound_ty, file_path: file_path, ivar_typer: ivar_typer)
          end
          if idx = text.index("::")
            head = text[0, idx]
            tail = text[idx + 2..]
            if !head.empty? && !tail.empty? && (bound_ty = bindings[head]?)
              return nil if deep_unknown?(table, bound_ty) || table[bound_ty].kind.number?
              return resolve(table, def_map, node_loader, tail, bound_ty, staged: staged, file_path: file_path, ivar_typer: ivar_typer)
            end
          end
        end

        scope_def = table[scope_t].def_id || Semantics::DefMap::PROGRAM
        params = table[scope_t].def_id.try { |d| def_map[d].type_params } || [] of String
        params.each_with_index do |p, i|
          next unless p == text
          arg = table[scope_t].args[i]?
          resolved_ty = arg || table.type_param(p, scope_def == Semantics::DefMap::PROGRAM ? nil : scope_def)
          return nil if deep_unknown?(table, resolved_ty)
          return number_or_ref(table, def_map, node_loader, resolved_ty, file_path: file_path, ivar_typer: ivar_typer)
        end

        if res = resolve_in_ns(table, def_map, node_loader, text, scope_def, params, bindings, staged, file_path, file, ivar_typer)
          return res
        end
        if owner_ns && owner_ns != scope_def
          return resolve_in_ns(table, def_map, node_loader, text, owner_ns, params, bindings, staged, file_path, file, ivar_typer)
        end
        nil
      end

      private def self.resolve_in_ns(
        table : Types::TypeTable,
        def_map : Semantics::DefMap,
        node_loader : Semantics::Site -> Syntax::Node?,
        text : String,
        ns : Semantics::TypeId,
        params : Array(String),
        bindings : Hash(String, TId)?,
        staged : Hash({Semantics::TypeId, String}, Macros::Value)?,
        file_path : FileId -> String?,
        file : FileId?,
        ivar_typer : IvarTyper?,
      ) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
        if owner = def_map.shadowing_constant_owner(text, ns, file: file)
          return resolve_constant_in(table, def_map, node_loader, owner, text, staged, file_path, ivar_typer, file: owner == Semantics::DefMap::PROGRAM ? file : nil, include_private: true)
        end
        param_scope = {} of String => TId
        ty_bindings = {} of TId => TId
        owner_id = ns == Semantics::DefMap::PROGRAM ? nil : ns
        params.each { |p| param_scope[p] = table.type_param(p, owner_id) }
        bindings.try &.each do |k, v|
          tp = param_scope[k]? || (param_scope[k] = table.type_param(k))
          ty_bindings[tp] = v
        end
        ty = Types::TypeExprParser.parse(text, table, ns, param_scope, file: file)
        ty = Types::Subst.apply(table, ty, ty_bindings) unless ty_bindings.empty?
        unless deep_unknown?(table, ty)
          return number_or_ref(table, def_map, node_loader, ty, file_path: file_path, ivar_typer: ivar_typer)
        end
        resolve_constant(table, def_map, node_loader, text, ns, staged, file_path, file, ivar_typer)
      end

      private def self.number_or_ref(
        table : Types::TypeTable,
        def_map : Semantics::DefMap,
        node_loader : Semantics::Site -> Syntax::Node?,
        ty : TId,
        *,
        file_path : FileId -> String?,
        ivar_typer : IvarTyper? = nil,
      ) : Macros::TypeRef | Macros::Value
        t = table[ty]
        if t.kind.number?
          Macros::NumV.new(t.number)
        else
          new(table, def_map, node_loader, ty, file_path: file_path, ivar_typer: ivar_typer)
        end
      end

      # Rebinds stored `DeclTypeRef`/`ParamTypeRef` nodes inside a committed
      # constant value to `MacroTypeRef` backed by *table*, deep-cloning
      # containers so expression-macro mutations stay isolated.
      def self.rebind_value(
        val : Macros::Value,
        table : Types::TypeTable,
        def_map : Semantics::DefMap,
        node_loader : Semantics::Site -> Syntax::Node?,
        file_path : FileId -> String? = ->(_f : FileId) { nil.as(String?) },
        ivar_typer : IvarTyper? = nil,
      ) : Macros::Value
        case val
        when Macros::TypeNodeV
          if ty = rebind_type_ref(val.ref, table, def_map)
            Macros::TypeNodeV.new(new(table, def_map, node_loader, ty, file_path: file_path, ivar_typer: ivar_typer))
          else
            val
          end
        when Macros::ArrV
          arr : Macros::ArrV? = nil
          Macros.guard_container(val) do
            arr = Macros::ArrV.new(
              val.elems.map { |e| rebind_value(e, table, def_map, node_loader, file_path, ivar_typer) },
              val.of.try { |o| rebind_value(o, table, def_map, node_loader, file_path, ivar_typer) },
            )
          end
          arr.not_nil!
        when Macros::TupV
          tup : Macros::TupV? = nil
          Macros.guard_container(val) do
            tup = Macros::TupV.new(val.elems.map { |e| rebind_value(e, table, def_map, node_loader, file_path, ivar_typer) })
          end
          tup.not_nil!
        when Macros::HashV
          hash : Macros::HashV? = nil
          Macros.guard_container(val) do
            hash = Macros::HashV.new(
              val.entries.map { |e| Macros::PairV.new(rebind_value(e.key, table, def_map, node_loader, file_path, ivar_typer), rebind_value(e.value, table, def_map, node_loader, file_path, ivar_typer)) },
              val.of.try { |o| Macros::PairV.new(rebind_value(o.key, table, def_map, node_loader, file_path, ivar_typer), rebind_value(o.value, table, def_map, node_loader, file_path, ivar_typer)) },
            )
          end
          hash.not_nil!
        when Macros::NTupV
          ntup : Macros::NTupV? = nil
          Macros.guard_container(val) do
            ntup = Macros::NTupV.new(
              val.entries.map { |e| Macros::NamedV.new(e.name, rebind_value(e.value, table, def_map, node_loader, file_path, ivar_typer)) },
            )
          end
          ntup.not_nil!
        when Macros::RangeV
          range : Macros::RangeV? = nil
          Macros.guard_container(val) do
            range = Macros::RangeV.new(
              rebind_value(val.from, table, def_map, node_loader, file_path, ivar_typer),
              rebind_value(val.to, table, def_map, node_loader, file_path, ivar_typer),
              val.exclusive,
            )
          end
          range.not_nil!
        when Macros::StringInterpV
          interp_v : Macros::StringInterpV? = nil
          Macros.guard_container(val) do
            interp_v = Macros::StringInterpV.new(
              val.pieces.map { |p| p.is_a?(Macros::Value) ? rebind_value(p, table, def_map, node_loader, file_path, ivar_typer).as(String | Macros::Value) : p },
            )
          end
          interp_v.not_nil!
        else
          val
        end
      end

      private def self.rebind_type_ref(
        ref : Macros::TypeRef,
        table : Types::TypeTable,
        def_map : Semantics::DefMap,
      ) : TId?
        case ref
        when Semantics::DeclTypeRef
          ty = if args = ref.type_args
                 bound = [] of TId
                 args.each do |a|
                   b = rebind_type_ref(a, table, def_map) || return nil
                   bound << b
                 end
                 table.named(ref.id, bound)
               else
                 bare(table, def_map, ref.id)
               end
          ref.metaclass? ? table.metaclass(ty) : ty
        when Semantics::UnionTypeRef
          members = [] of TId
          ref.members.each do |m|
            b = rebind_type_ref(m, table, def_map) || return nil
            members << b
          end
          ty = table.raw_union(members)
          ref.metaclass? ? table.metaclass(ty) : ty
        when Semantics::ParamTypeRef
          table.type_param(ref.name)
        else
          nil
        end
      end

      def self.stage_constant(
        owner : Semantics::TypeId,
        name : String,
        site : Semantics::Site,
        committed : Macros::Value?,
        val_node : Syntax::Node?,
        table : Types::TypeTable,
        def_map : Semantics::DefMap,
        node_loader : Semantics::Site -> Syntax::Node?,
        staged : Hash({Semantics::TypeId, String}, Macros::Value)?,
        *,
        file_path : FileId -> String? = ->(_f : FileId) { nil.as(String?) },
        ivar_typer : IvarTyper? = nil,
      ) : Macros::Value | Nil
        key = {owner, name}
        if staged && (existing = staged[key]?)
          return existing
        end
        if committed
          copy = rebind_value(committed, table, def_map, node_loader, file_path, ivar_typer)
          staged[key] = copy if staged && copy.mutable_container?
          return copy
        end
        return nil unless val_node
        file = file_path.call(site.file) || ""
        line = val_node.lines[0].to_i + 1
        converted = Macros::Converter.new(Macros::Host.new, file, line).convert(val_node)
        if staged && Semantics::DeclHost.container_syntax_node?(val_node) && converted.mutable_container?
          staged[key] = converted
        end
        converted
      end

      # True when *ty* or any nested arg is Unknown (`Array(Foo)` with
      # `Foo` unresolvable) — such a type must not reach the output.
      protected def self.deep_unknown?(table : Types::TypeTable, ty : TId) : Bool
        t = table[ty]
        return true if t.kind.unknown?
        t.args.any? { |a| deep_unknown?(table, a) }
      end

      private def self.resolve_constant(
        table : Types::TypeTable,
        def_map : Semantics::DefMap,
        node_loader : Semantics::Site -> Syntax::Node?,
        text : String,
        scope_def : Semantics::TypeId,
        staged : Hash({Semantics::TypeId, String}, Macros::Value)?,
        file_path : FileId -> String?,
        file : FileId?,
        ivar_typer : IvarTyper?,
      ) : Macros::Value | Syntax::Node | Nil
        if idx = text.rindex("::")
          prefix = text[0, idx]
          name = text[idx + 2..]
          return nil if name.empty?
          owner = prefix.empty? ? Semantics::DefMap::PROGRAM : def_map.lookup_path(prefix, scope_def, file: file)
          return nil unless owner
          resolve_constant_in(table, def_map, node_loader, owner, name, staged, file_path, ivar_typer, file: nil, include_private: false)
        else
          cur = scope_def.as(Semantics::TypeId?)
          while c = cur
            if res = resolve_constant_in(table, def_map, node_loader, c, text, staged, file_path, ivar_typer, file: c == Semantics::DefMap::PROGRAM ? file : nil, include_private: true)
              return res
            end
            cur = def_map[c].namespace
          end
          nil
        end
      end

      private def self.resolve_constant_in(
        table : Types::TypeTable,
        def_map : Semantics::DefMap,
        node_loader : Semantics::Site -> Syntax::Node?,
        owner : Semantics::TypeId,
        name : String,
        staged : Hash({Semantics::TypeId, String}, Macros::Value)?,
        file_path : FileId -> String?,
        ivar_typer : IvarTyper?,
        *,
        file : FileId? = nil,
        include_private : Bool = true,
      ) : Macros::Value | Syntax::Node | Nil
        declaring_owner, site = def_map.lookup_constant_site(owner, name, file: file, include_private: include_private) || return nil
        committed = def_map.constant_values[{declaring_owner, name}]?
        val_node = committed ? nil : node_loader.call(site).try { |n| constant_value_node(n) }
        stage_constant(declaring_owner, name, site, committed, val_node, table, def_map, node_loader, staged, file_path: file_path, ivar_typer: ivar_typer)
      end

      def self.bare(table : Types::TypeTable, def_map : Semantics::DefMap, id : Semantics::TypeId) : TId
        table.named(id, table.owner_type_params(id))
      end

      # The `value` child of a `const_assign` node.
      def self.constant_value_node(node : Syntax::Node) : Syntax::Node?
        node.field(Syntax::Field::Value) ||
          node.named_children.reject(&.kind.constant?).last?
      end

      private def bare(id : Semantics::TypeId) : TId
        MacroTypeRef.bare(@table, @def_map, id)
      end

      private def tref(ty : TId) : V
        Macros::TypeNodeV.new(MacroTypeRef.new(@table, @def_map, @node_loader, ty, file_path: @file_path, ivar_typer: @ivar_typer))
      end

      private def def_id : Semantics::TypeId?
        @table[@ty].def_id
      end

      private def uninstantiated_named?(ty : TId) : Bool
        t = @table[ty]
        return false unless t.kind.named?
        id = t.def_id || return false
        return true if t.args.empty?
        params = @def_map[id].type_params
        return false unless t.args.size == params.size
        t.args.zip(params).all? do |a, p|
          at = @table[a]
          at.kind.type_param? && at.def_id == id && at.def_scope == 0_u64 && at.param == p
        end
      end

      private def nilable_ty?(ty : TId) : Bool
        t = @table[ty]
        case t.kind
        when .metaclass?
          false
        when .union?
          t.args.any? { |a| nilable_ty?(a) }
        when .named?
          return true if @table.nil_type?(ty)
          if (id = t.def_id) && uninstantiated_named?(ty)
            Semantics::DeclTypeRef.nilable?(@def_map, id, false)
          else
            false
          end
        else
          false
        end
      end

      private def compare_subtype(other : MacroTypeRef, method : String) : Macros::BoolV?
        case method
        when "<"
          return Macros::BoolV.new(false) if @ty == other.ty
          imp = implements_ty?(@ty, other.ty)
          imp.nil? ? nil : Macros::BoolV.new(imp)
        when "<="
          imp = implements_ty?(@ty, other.ty)
          imp.nil? ? nil : Macros::BoolV.new(imp)
        when ">"
          return Macros::BoolV.new(false) if @ty == other.ty
          imp = implements_ty?(other.ty, @ty)
          imp.nil? ? nil : Macros::BoolV.new(imp)
        when ">="
          imp = implements_ty?(other.ty, @ty)
          imp.nil? ? nil : Macros::BoolV.new(imp)
        else
          nil
        end
      end

      private def implements_ty?(sub : TId, sup : TId) : Bool?
        return true if sub == sup
        tsub = @table[sub]
        tsup = @table[sup]

        return true if tsub.kind.no_return?

        if tsub.kind.metaclass? || tsup.kind.metaclass?
          if tsub.kind.metaclass? && tsup.kind.metaclass?
            return implements_ty?(tsub.args[0], tsup.args[0])
          elsif tsub.kind.metaclass? && tsup.kind.named?
            sup_name = tsup.def_id.try { |d| @def_map[d].full_name }
            return sup_name == "Class" || sup_name == "Object"
          end
          return false
        end

        if tsub.kind.union?
          tsub.args.each do |m|
            r = implements_ty?(m, sup)
            return nil if r.nil?
            return false unless r
          end
          return true
        end

        if tsup.kind.union?
          saw_nil = false
          tsup.args.each do |m|
            r = implements_ty?(sub, m)
            return true if r == true
            saw_nil = true if r.nil?
          end
          return saw_nil ? nil : false
        end

        if (tsub.kind.tuple? || tsub.kind.named_tuple? || tsub.kind.proc?) && tsup.kind.named? && uninstantiated_named?(sup)
          sub_name = tsub.kind.tuple? ? "Tuple" : (tsub.kind.named_tuple? ? "NamedTuple" : "Proc")
          if (a = @def_map.lookup_path(sub_name, Semantics::DefMap::PROGRAM)) && (b = tsup.def_id)
            return true if a == b
            return @def_map.ancestors(a).includes?(b)
          end
        end

        if tsub.kind.named? && tsup.kind.named?
          a = tsub.def_id || return nil
          b = tsup.def_id || return nil
          if uninstantiated_named?(sup)
            return true if a == b
            return @def_map.ancestors(a).includes?(b)
          else
            if a == b
              return false if uninstantiated_named?(sub)
              return sub == sup
            end
            return false unless @def_map.ancestors(a).includes?(b)
            b_params = @def_map[b].type_params
            unless b_params.empty?
              bindings = @table.generic_bindings_for(a, tsub.args, b)
              b_args = b_params.map { |p| bindings[@table.type_param(p, b)]? || @table.unknown }
              anc = @table.named(b, b_args)
              return implements_ty?(anc, sup) unless MacroTypeRef.deep_unknown?(@table, anc)
            end
            return nil
          end
        end

        nil
      end

      protected def ty_def_id : Semantics::TypeId?
        def_id
      end

      private def type_name(generic_args : Bool) : String
        id = def_id
        return to_s if generic_args || id.nil?
        @def_map[id].full_name
      end

      private def type_vars : V?
        vars = [] of V
        return Macros::ArrV.new(vars) if @table[@ty].kind.metaclass?
        params = info.try(&.type_params) || return Macros::ArrV.new(vars)
        if uninstantiated_named?(@ty)
          return Macros::ArrV.new(params.map { |p| Macros::MacroIdV.new(p).as(V) })
        end
        params.each_with_index do |p, i|
          arg = @table[@ty].args[i]?
          return nil if arg && @table[arg].kind.unknown?
          vars << if arg
            @table[arg].kind.number? ? Macros::NumV.new(@table[arg].number).as(V) : tref(arg)
          else
            Macros::MacroIdV.new(p).as(V)
          end
        end
        Macros::ArrV.new(vars)
      end

      private def instance_vars : V
        t = @table[@ty]
        return Macros::ArrV.new([] of V) unless t.kind.named?
        id = t.def_id || return Macros::ArrV.new([] of V)
        kind = @def_map[id].kind
        return Macros::ArrV.new([] of V) unless kind.class? || kind.struct? || kind.module?
        order = [] of String
        by_name = {} of String => Array(Semantics::Site)
        @def_map.ancestors(id).reverse_each do |anc|
          @def_map[anc].members.each do |mname, sites|
            next unless mname.starts_with?('@') && !mname.starts_with?("@@")
            iv_sites = sites.select do |s|
              s.item.kind.instance_var? && !(s.item.origin.assigned_or_param? && s.item.doc.try(&.starts_with?("self.")))
            end
            next if iv_sites.empty?
            unless by_name.has_key?(mname)
              order << mname
              by_name[mname] = [] of Semantics::Site
            end
            by_name[mname].concat(iv_sites)
          end
        end
        Macros::ArrV.new(order.map do |mname|
          Macros::MetaVarV.new(
            MacroMetaVarRef.new(@table, @def_map, @node_loader, @ty, mname.lchop('@'), by_name[mname],
              file_path: @file_path, ivar_typer: @ivar_typer)
          ).as(V)
        end)
      end

      private def member_sites(name : String, *, method : Bool) : Array(Semantics::Site)
        t = @table[@ty]
        if method && t.kind.metaclass?
          id = @table[t.args[0]].def_id || return [] of Semantics::Site
          return @def_map.lookup_class_member(id, name).compact_map do |(s, _)|
            s if s.item.kind.def? || s.item.kind.macro?
          end
        end
        id = t.def_id || return [] of Semantics::Site
        @def_map.lookup_member(id, name).select do |s|
          method ? (s.item.kind.def? || s.item.kind.macro?) : s.item.kind.constant?
        end
      end

      private def method_sites(all : Bool) : Array(Semantics::Site)
        t = @table[@ty]
        class_level = t.kind.metaclass?
        id = (class_level ? @table[t.args[0]].def_id : t.def_id) || return [] of Semantics::Site
        sites = [] of Semantics::Site
        ids = if !all
                [id]
              elsif class_level
                @def_map.superclass_chain(id)
              else
                @def_map.ancestors(id)
              end
        ids.each do |tid|
          @def_map[tid].members.each do |k, ss|
            next unless class_level ? k.starts_with?("self.") : !k.starts_with?("self.")
            ss.each { |s| sites << s if s.item.kind.def? || s.item.kind.macro? }
          end
          if class_level && all
            @def_map.extends(tid).reverse_each do |ext|
              @def_map.ancestors(ext).each do |aid|
                @def_map[aid].members.each do |k, ss|
                  next if k.starts_with?("self.")
                  ss.each { |s| sites << s if s.item.kind.def? || s.item.kind.macro? }
                end
              end
            end
          end
        end
        sites.uniq { |s| {s.file.value, s.item.range.start, s.item.name, s.item.expansion, s.item.fact_key} }
      end

      private def def_value(site : Semantics::Site) : V?
        node = @node_loader.call(site) || return nil
        Macros::NodeV.new(node, "Def")
      end

      private def constant_sites : Array(Semantics::Site)
        sites = [] of Semantics::Site
        if i = info
          i.members.each_value do |ss|
            ss.each { |s| sites << s if s.item.kind.constant? }
          end
        end
        sites
      end

      private def subclass_ids(all : Bool) : Array(Semantics::TypeId)
        id = def_id || return [] of Semantics::TypeId
        result = [] of Semantics::TypeId
        seen = Set{id}
        queue = [id]
        while (cur = queue.shift?)
          @def_map.subtypes(cur).each do |s|
            next unless @def_map.superclass(s) == cur && seen.add?(s)
            result << s
            queue << s if all
          end
        end
        result
      end

      private def includer_ids(all : Bool) : Array(Semantics::TypeId)
        id = def_id || return [] of Semantics::TypeId
        pool = all ? @def_map.descendants(id) : @def_map.subtypes(id)
        pool.select { |s| @def_map.includes(s).includes?(id) }
      end

      private def annotation_nodes(match : MacroTypeRef? = nil) : Array(Syntax::Node)
        i = info || return [] of Syntax::Node
        nodes = [] of Syntax::Node
        i.sites.each do |site|
          site.item.annotations.each do |text|
            entry = Syntax::AnnotationCache.get(text) || next
            if match.nil? || ((name = entry.const_name) && annotation_matches?(name, match))
              nodes << entry.node
            end
          end
        end
        nodes
      end

      private def annotation_matches?(name : String, match : MacroTypeRef) : Bool
        resolved = MacroTypeRef.resolve(@table, @def_map, @node_loader, name, @ty, file_path: @file_path)
        resolved.is_a?(MacroTypeRef) && resolved == match
      end

      private def tuple_size : V?
        t = @table[@ty]
        return nil unless t.kind.tuple? || t.kind.named_tuple?
        Macros::NumV.new(t.args.size.to_i64)
      end

      private def tuple_keys : V?
        t = @table[@ty]
        return nil unless t.kind.named_tuple?
        Macros::ArrV.new(t.names.map { |n| Macros::MacroIdV.new(n).as(V) })
      end

      private def tuple_index(arg : V?) : V?
        t = @table[@ty]
        case arg
        when Macros::NumV
          return nil unless t.kind.tuple? || t.kind.named_tuple?
          i = arg.num.to_i
          i += t.args.size if i < 0
          (e = t.args[i]?) ? tref(e) : Macros::NilV.new
        when Macros::SymV
          return nil unless t.kind.named_tuple?
          (i = t.names.index(arg.name)) ? tref(t.args[i]) : Macros::NilV.new
        else
          nil
        end
      end

      private def named_bool(named : Array(Macros::NamedV), name : String, default : Bool) : Bool
        e = named.find(&.name.== name) || return default
        e.value.truthy?
      end

      private def type_arg(v : V?) : MacroTypeRef?
        v.is_a?(Macros::TypeNodeV) ? v.ref.as?(MacroTypeRef) : nil
      end

      private def name_arg(v : V?) : String?
        case v
        when Macros::SymV     then v.name
        when Macros::StrV     then v.value
        when Macros::MacroIdV then v.text
        end
      end

      private def kind_pred(& : Semantics::TypeKind -> Bool) : Macros::BoolV
        Macros::BoolV.new(!!(id = def_id) && yield(@def_map[id].kind))
      end
    end

    # `Macros::MetaVarRef` over (TypeTable, DefMap, owner TyId, ivar name) for
    # `TypeNode#instance_vars` inside def-body and value-position macros.
    class MacroMetaVarRef < Macros::MetaVarRef
      alias V = Macros::Value
      alias TId = Types::TyId

      getter name : String
      protected getter owner_ty : TId

      def initialize(
        @table : Types::TypeTable,
        @def_map : Semantics::DefMap,
        @node_loader : Semantics::Site -> Syntax::Node?,
        @owner_ty : TId,
        @name : String,
        @sites : Array(Semantics::Site),
        *,
        @file_path : FileId -> String? = ->(_f : FileId) { nil.as(String?) },
        @ivar_typer : MacroTypeRef::IvarTyper? = nil,
      )
      end

      def to_s(io : IO) : Nil
        io << @name
      end

      def ==(other : Macros::MetaVarRef) : Bool
        other.is_a?(MacroMetaVarRef) && other.owner_ty == @owner_ty && other.name == @name
      end

      def call(method : String, args : Array(V), named : Array(Macros::NamedV),
               block : Macros::CallBlock?, interp : Macros::Interpreter) : V?
        case method
        when "type"
          ty = resolved_type || return nil
          Macros::TypeNodeV.new(MacroTypeRef.new(@table, @def_map, @node_loader, ty, file_path: @file_path, ivar_typer: @ivar_typer))
        when "has_default_value?"
          Macros::BoolV.new(!default_value_node.nil?)
        when "default_value"
          if n = default_value_node
            interp.convert(n)
          else
            Macros::NilV.new
          end
        when "annotation"
          match = args.first?.as?(Macros::TypeNodeV).try(&.ref.as?(MacroTypeRef)) || return nil
          (a = annotation_nodes(match).first?) ? Macros::NodeV.new(a, "Annotation") : Macros::NilV.new
        when "annotations"
          anns = if a = args.first?
                   (m = a.as?(Macros::TypeNodeV).try(&.ref.as?(MacroTypeRef))) ? annotation_nodes(m) : return nil
                 else
                   annotation_nodes
                 end
          Macros::ArrV.new(anns.map { |a| Macros::NodeV.new(a, "Annotation").as(V) })
        else
          nil
        end
      end

      private def resolved_type : TId?
        t = @table[@owner_ty]
        owner_id = t.def_id || return nil
        ivar_name = "@#{@name}"
        raw = if typer = @ivar_typer
                typer.call(owner_id, ivar_name)
              else
                info = @def_map[owner_id]
                self_t = @table.named(owner_id, @table.owner_type_params(owner_id))
                ctx = Types::DefContext.new(owner_id, self_t, info.type_params)
                Types::Infer.ivar_type(@def_map, @table, owner_id, ivar_name, false, ctx, source_loader: @node_loader)
              end
        return nil if @table.unknown?(raw)
        bindings = @table.generic_bindings(owner_id, t.args)
        ty = Types::Subst.apply(@table, raw, bindings)
        MacroTypeRef.deep_unknown?(@table, ty) ? nil : ty
      end

      private def default_value_node : Syntax::Node?
        @sites.each do |site|
          item = site.item
          next if item.origin.assigned_or_param? || item.origin.compiler?
          node = @node_loader.call(site) || next
          case node.kind
          when .type_declaration?
            if val = node.field(Syntax::Field::Value)
              return val
            end
          when .assign?
            if rhs = node.field(Syntax::Field::Rhs)
              return rhs
            end
          when .call?
            if val = accessor_default_node(node, item.name_range)
              return val
            end
          end
        end
        nil
      end

      private def accessor_default_node(call_node : Syntax::Node, name_range : TextRange) : Syntax::Node?
        args = call_node.field(Syntax::Field::Arguments).try(&.named_children) || return nil
        args.each do |arg|
          next unless arg.range.covers?(name_range)
          case arg.kind
          when .type_declaration?
            return arg.field(Syntax::Field::Value)
          when .assign?
            return arg.field(Syntax::Field::Rhs)
          end
        end
        nil
      end

      private def annotation_nodes(match : MacroTypeRef? = nil) : Array(Syntax::Node)
        nodes = [] of Syntax::Node
        @sites.each do |site|
          site.item.annotations.each do |text|
            entry = Syntax::AnnotationCache.get(text) || next
            if match.nil? || ((name = entry.const_name) && annotation_matches?(name, match))
              nodes << entry.node
            end
          end
        end
        nodes
      end

      private def annotation_matches?(name : String, match : MacroTypeRef) : Bool
        resolved = MacroTypeRef.resolve(@table, @def_map, @node_loader, name, @owner_ty, file_path: @file_path, ivar_typer: @ivar_typer)
        resolved.is_a?(MacroTypeRef) && resolved == match
      end
    end

    # `Macros::Host` backed by `Types::Engine` for value-position macro calls
    # and inline `def`-body macro expansion.
    class MacroHost < Macros::Host
      include ConstantStager

      getter staged_constants : Hash({Semantics::TypeId, String}, Macros::Value) = {} of {Semantics::TypeId, String} => Macros::Value

      def initialize(
        @engine : Engine,
        @locals : Set(String),
        @scope : TyId,
        @owner_ns : Semantics::TypeId? = nil,
        @def_node : Syntax::Node? = nil,
        @bindings : Hash(String, TyId)? = nil,
        @file : FileId? = nil,
      )
      end

      def local?(name : String) : Bool
        @locals.includes?(name)
      end

      def flag?(name : String) : Bool?
        @engine.def_map.flags.includes?(name)
      end

      def crystal_version : String?
        @engine.crystal_version
      end

      # `@type` is the expansion scope's instance type.
      def at_type : Macros::Value?
        return nil if @engine.table[@scope].kind.unknown?
        Macros::TypeNodeV.new(type_ref(@scope))
      end

      def at_top_level : Macros::Value?
        Macros::TypeNodeV.new(type_ref(@engine.table.named(Semantics::DefMap::PROGRAM)))
      end

      def at_def : Macros::Value?
        @def_node.try { |n| Macros::NodeV.new(n, "Def") }
      end

      def resolve_path(text : String) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
        return nil if @engine.table[@scope].kind.unknown?
        MacroTypeRef.resolve(@engine.table, @engine.def_map, node_loader, text, @scope,
          owner_ns: @owner_ns, bindings: @bindings, staged: @staged_constants,
          file_path: file_path_loader, file: @file, ivar_typer: ivar_typer)
      end

      private def type_ref(ty : TyId) : Macros::TypeRef
        MacroTypeRef.new(@engine.table, @engine.def_map, node_loader, ty, file_path: file_path_loader, ivar_typer: ivar_typer)
      end

      private def ivar_typer : MacroTypeRef::IvarTyper
        ->(owner : Semantics::TypeId, name : String) {
          ctx = DefContext.new(owner, @engine.self_type(owner), @engine.def_map[owner].type_params)
          @engine.ivar_type(owner, name, false, ctx)
        }
      end

      private def node_loader : Semantics::Site -> Syntax::Node?
        ->(site : Semantics::Site) { @engine.def_node(site) }
      end

      private def file_path_loader : FileId -> String?
        ->(file : FileId) { @engine.file_path(file) }
      end
    end
  end
end
