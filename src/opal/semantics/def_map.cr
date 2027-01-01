require "../items"
require "../syntax"
require "../macros/interpreter"
require "./build_stats"
require "./expansion_store"

module Opal::Semantics
  # Identity of a merged type/namespace in a `DefMap`.
  record TypeId, value : Int32

  # A source location of a declaration.
  record Site, file : FileId, item : Items::Item

  # A confirmed declaration-level macro error recorded during `DefMapBuilder`
  # evaluation (e.g. explicit `{% raise "..." %}` or `node.raise("...")`).
  record MacroDiagnostic,
    file : FileId,
    range : TextRange,
    kind : Macros::FailureKind,
    message : String,
    macro_file : FileId? = nil,
    macro_range : TextRange? = nil,
    macro_name : String? = nil

  # Kinds of merged semantic namespaces.
  enum TypeKind
    Program # top-level
    Module
    Class
    Struct
    Enum
    Lib
    Annotation
    CStruct
    CUnion
    Alias
    TypeDef

    def self.from(kind : Items::ItemKind) : self
      case kind
      when .module?     then Module
      when .class?      then Class
      when .struct?     then Struct
      when .enum?       then Enum
      when .lib?        then Lib
      when .annotation? then Annotation
      when .c_struct?   then CStruct
      when .c_union?    then CUnion
      when .alias?      then Alias
      when .type_def?   then TypeDef
      else                   raise ArgumentError.new("not a type item: #{kind}")
      end
    end
  end

  # One semantic type: every reopening of `class Foo` across files shares one
  # `TypeInfo` with several `sites`.
  class TypeInfo
    getter id : TypeId
    # Mutable only so an implicitly created namespace (from `class A::B`
    # before `A` is seen) can take the kind of its later real declaration.
    property kind : TypeKind
    getter name : String
    getter full_name : String
    getter namespace : TypeId?
    getter sites = [] of Site
    getter types = {} of String => TypeId
    # Non-type members (defs, macros, constants, ivars, ...) by name.
    getter members = Hash(String, Array(Site)).new { |h, k| h[k] = [] of Site }
    getter type_params = [] of String
    property splat_index : Int32? = nil
    # Raw superclass / include / extend texts with the site they come from;
    # resolved lazily by `DefMap`.
    getter superclass_refs = [] of {String, Site}
    getter include_refs = [] of {String, Site}
    getter extend_refs = [] of {String, Site, TypeId?}
    property? private_type = false
    # Set only for top-level file-private types (Crystal's per-file FileModule),
    # stored in `DefMap#@file_types[file]` rather than `PROGRAM.types`.
    property private_file : FileId? = nil
    # Pre-prelude compiler intrinsic identity (`Program#initialize`): exists
    # for lookup/subtyping before source files are walked, with zero fabricated
    # editable sites until reopened by real source.
    property? intrinsic = false
    property? intrinsic_abstract = false
    # Set on the first declaration of a `@[Flags]` / `@[::Flags]` enum.
    property? flags_enum = false

    def initialize(@id, @kind, @name, @full_name, @namespace)
    end

    def each_member_site(& : Site ->) : Nil
      @members.each_value { |sites| sites.each { |s| yield s } }
    end

    def doc : String?
      @sites.each { |s| (d = s.item.doc) && return d }
      nil
    end

    # Sites to show in user-facing navigation, hover, type hierarchy, and rename.
    # Synthetic macro reopenings (e.g. `class ::{{ @type }}` from `macro finished`)
    # are filtered out whenever real-source declarations exist; macro-only types
    # fall back to deduplicated sites.
    def declaration_sites : Array(Site)
      real = @sites.select { |s| s.item.origin.source? || s.item.exact_source? }
      return real unless real.empty?
      @sites.uniq { |s| {s.file, s.item.name_range} }
    end
  end

  # Workspace-wide merged declaration index.
  #
  # Built from per-file `ItemTree`s. Path lookup follows the compiler
  # (semantic/path_lookup.cr): own types, then self-name, then ancestors,
  # then the enclosing namespace for the first segment only. Conditional
  # items whose flags evaluate to false for the target are skipped.
  class DefMap
    # Totals from the `DefMapBuilder#build` that produced this map. Zero for
    # a map assembled without expansion.
    property stats : BuildStats = BuildStats::ZERO
    # Types/namespaces where declaration-level macro expansion, inline macro
    # evaluation, or hooks failed or hit a budget cap during build. Carried into
    # `Types::DispatchResult(Coverage)` so diagnostics never claim complete
    # coverage over an incomplete type.
    getter incomplete_types = Set(TypeId).new
    # Confirmed declaration-level macro diagnostics per source file.
    getter macro_diagnostics = Hash(FileId, Array(MacroDiagnostic)).new { |h, k| h[k] = [] of MacroDiagnostic }
    getter types = [] of TypeInfo
    # Top-level file-private types per file (mirroring Crystal's FileModule).
    @file_types = Hash(FileId, Hash(String, TypeId)).new
    getter flags : Set(String)
    getter expansions = ExpansionStore.new
    # Source `def` bodies a macro actually read (`@type.methods`,
    # `method_added`, …). Empty unless something reflected a body, so a
    # normal def-body edit still skips a rebuild. Keyed by the def item's
    # range; the value is `StableHash` of that def's source text.
    getter reflected_def_bodies = Hash(FileId, Hash(TextRange, UInt64)).new
    # Method-list reflection queries (`@type.methods`, `all_methods`,
    # `has_method?`) observed by any declaration-time macro, hook, or inline
    # macro during this build — including ones whose output was empty or
    # failed (so no `Expansion` was installed).
    getter method_reflection_reads = [] of TypeMetaRead
    # Committed macro values for constants mutated during declaration macro
    # expansion, keyed by `{declaring_type_id, constant_name}`.
    getter constant_values = {} of {TypeId, String} => Macros::Value
    # Owning type for redirected explicit-receiver defs (`def Foo.bar` where
    # resolved owner != lexical ns), keyed by `Item#object_id`.
    @member_owners = {} of UInt64 => TypeId
    # Real-file / exact-source explicit-receiver defs whose body introduces
    # their target type's namespace (`name_range.start..range.end`).
    @explicit_def_sites = [] of {FileId, Items::Item, TypeId}
    # Top-level non-type items (top-level defs, macros, constants).
    @ancestors_cache = {} of TypeId => Array(TypeId)
    # Segments of every superclass / include / extend / alias target text seen
    # so far, used to skip full hierarchy invalidation when declaring a new
    # leaf type that no existing type references.
    @ref_segments = Set(String).new
    # Segments and lookup scopes present in `@path_cache`, used to skip
    # clearing `@path_cache` when a new leaf type cannot shadow any entry.
    @path_cache_segments = Set(String).new
    @path_cache_froms = Set(TypeId).new
    # Cached single-annotation digests for `DeclTypeRef.query_digest`, keyed
    # by `{type_id, annotation_type_id}`; cleared when annotations or paths change.
    getter annotation_digest_cache = {} of {TypeId, TypeId} => UInt64
    # Cached names of defs taking a named block param (`&block`), populated
    # lazily by `Types::Infer#capturing_name?`. Lives on the DefMap so
    # multiple live views never thrash a shared class cache.
    property capturing_names : Set(String)? = nil
    # Compiler-synthesized enum predicates and `@[Flags]` `None`/`All`/`none?`
    # items paired with their anchor item (member constant or enum declaration)
    # so in-place position updates (`#positions_changed`) keep them aligned.
    @enum_derived = [] of {Items::Item, Items::Item}
    @enum_derived_ids = Set(UInt64).new

    PROGRAM = TypeId.new(0)

    # Pre-prelude intrinsic types created by Crystal's `Program#initialize`
    # (`compiler/crystal/program.cr:156-265`) before loading `prelude.cr`.
    # `Void`, `NoReturn`, and compiler built-in annotations stay outside
    # `DefMap` so `TypeExprParser`, `IDE::PseudoDocs`, and `IDE::Annotations`
    # keep their dedicated handling. Variadic structural types (`Tuple`,
    # `NamedTuple`, `Proc`, `Union`) keep empty `type_params` matching stdlib
    # source (`struct Tuple`, etc.).
    record IntrinsicSpec,
      name : String,
      kind : TypeKind,
      abstract : Bool = false,
      type_params : Array(String) = [] of String

    INTRINSIC_TYPES = [
      IntrinsicSpec.new("Object", TypeKind::Class, abstract: true),
      IntrinsicSpec.new("Reference", TypeKind::Class),
      IntrinsicSpec.new("Value", TypeKind::Struct, abstract: true),
      IntrinsicSpec.new("Struct", TypeKind::Struct, abstract: true),
      IntrinsicSpec.new("Number", TypeKind::Struct, abstract: true),
      IntrinsicSpec.new("Int", TypeKind::Struct, abstract: true),
      IntrinsicSpec.new("Int8", TypeKind::Struct),
      IntrinsicSpec.new("UInt8", TypeKind::Struct),
      IntrinsicSpec.new("Int16", TypeKind::Struct),
      IntrinsicSpec.new("UInt16", TypeKind::Struct),
      IntrinsicSpec.new("Int32", TypeKind::Struct),
      IntrinsicSpec.new("UInt32", TypeKind::Struct),
      IntrinsicSpec.new("Int64", TypeKind::Struct),
      IntrinsicSpec.new("UInt64", TypeKind::Struct),
      IntrinsicSpec.new("Int128", TypeKind::Struct),
      IntrinsicSpec.new("UInt128", TypeKind::Struct),
      IntrinsicSpec.new("Float", TypeKind::Struct, abstract: true),
      IntrinsicSpec.new("Float32", TypeKind::Struct),
      IntrinsicSpec.new("Float64", TypeKind::Struct),
      IntrinsicSpec.new("Nil", TypeKind::Struct),
      IntrinsicSpec.new("Bool", TypeKind::Struct),
      IntrinsicSpec.new("Char", TypeKind::Struct),
      IntrinsicSpec.new("Symbol", TypeKind::Struct),
      IntrinsicSpec.new("Class", TypeKind::Class, abstract: true),
      IntrinsicSpec.new("Enum", TypeKind::Struct, abstract: true),
      IntrinsicSpec.new("Pointer", TypeKind::Struct, type_params: ["T"]),
      IntrinsicSpec.new("Tuple", TypeKind::Struct),
      IntrinsicSpec.new("NamedTuple", TypeKind::Struct),
      IntrinsicSpec.new("StaticArray", TypeKind::Struct, type_params: ["T", "N"]),
      IntrinsicSpec.new("Proc", TypeKind::Struct),
      IntrinsicSpec.new("Union", TypeKind::Struct),
      IntrinsicSpec.new("String", TypeKind::Class),
      IntrinsicSpec.new("Enumerable", TypeKind::Module, type_params: ["T"]),
      IntrinsicSpec.new("Indexable", TypeKind::Module, type_params: ["T"]),
      IntrinsicSpec.new("Array", TypeKind::Class, type_params: ["T"]),
      IntrinsicSpec.new("Hash", TypeKind::Class, type_params: ["K", "V"]),
      IntrinsicSpec.new("Regex", TypeKind::Class),
      IntrinsicSpec.new("Range", TypeKind::Struct, type_params: ["B", "E"]),
      IntrinsicSpec.new("Slice", TypeKind::Struct, type_params: ["T"]),
      IntrinsicSpec.new("Exception", TypeKind::Class),
      IntrinsicSpec.new("Crystal", TypeKind::Module),
      IntrinsicSpec.new("GC", TypeKind::Module),
    ]

    def initialize(@flags : Set(String) = Set(String).new, *, seed_intrinsics : Bool = false)
      @types << TypeInfo.new(PROGRAM, TypeKind::Program, "", "", nil)
      self.seed_intrinsics if seed_intrinsics
    end

    # Seeds Crystal's pre-prelude intrinsic types (`Program#initialize`) with
    # zero fabricated source sites so early prelude macros (e.g. `primitives.cr`)
    # can resolve and subtype them before their stdlib files are walked.
    # Subsequent real declarations merge into the same `TypeId`s.
    def seed_intrinsics : Nil
      INTRINSIC_TYPES.each do |spec|
        id = child_type(PROGRAM, spec.name, spec.kind)
        info = self[id]
        info.intrinsic = true
        info.intrinsic_abstract = true if spec.abstract
        info.type_params.concat(spec.type_params) if info.type_params.empty? && !spec.type_params.empty?
      end
      invalidate_caches
    end

    def program : TypeInfo
      @types[0]
    end

    # Records that declaration expansion inside *id* failed or hit a budget cap.
    def mark_type_incomplete(id : TypeId, *, generator_input : String? = nil) : Nil
      @incomplete_types << id
      return unless id == PROGRAM
      if generator_input
        words = @program_generator_words ||= Set(UInt64).new
        Syntax::Scan.each_word(generator_input) { |word| words << StableHash.hash(word) }
      else
        @other_program_failure = true
      end
    end

    @program_generator_words : Set(UInt64)?
    @other_program_failure = false

    # An external process has no declaration surface we can inspect. Keep
    # Program incomplete for inference and negative lookups, but distinguish
    # this case from a failed conditional, a partial include or a budget cut.
    # Even here a mention in the template, command or arguments is enough
    # to withhold diagnostics for that name. Never run the command to decide.
    def unrelated_program_generators?(name : String) : Bool
      words = @program_generator_words || return false
      return false if @other_program_failure || @stats.any_capped?
      return false unless name.ascii_only? && (name[0]?.try(&.ascii_letter?) || name.starts_with?('_'))
      return false if words.includes?(StableHash.hash(name)) || words.includes?(StableHash.hash("method_missing"))
      ancestors(PROGRAM).none? { |id| id != PROGRAM && @incomplete_types.includes?(id) }
    end

    def add_macro_diagnostic(diag : MacroDiagnostic) : Nil
      list = @macro_diagnostics[diag.file]
      list << diag unless list.includes?(diag)
    end

    def macro_diagnostics_for(file : FileId) : Array(MacroDiagnostic)
      @macro_diagnostics[file]? || [] of MacroDiagnostic
    end

    # True when *type_id* (or any ancestor / extended module for class-side
    # lookups) had a failed or capped declaration-level expansion, or the whole
    # build hit a global expansion cap.
    def declarations_incomplete?(type_id : TypeId, *, class_side : Bool = false) : Bool
      return true if @stats.any_capped?
      return false if @incomplete_types.empty?
      return true if ancestors(type_id).any? { |a| @incomplete_types.includes?(a) }
      if class_side
        superclass_chain(type_id).each do |tid|
          extends(tid).each do |ext|
            return true if ancestors(ext).any? { |a| @incomplete_types.includes?(a) }
          end
        end
      end
      false
    end

    # Top-level file-private types declared in *file*, if any.
    def file_types(file : FileId) : Hash(String, TypeId)?
      @file_types[file]?
    end

    # Declaring file if *id* is a top-level file-private type or nested inside one.
    def file_private_owner(id : TypeId) : FileId?
      cur = id.as(TypeId?)
      while c = cur
        if f = self[c].private_file
          return f
        end
        cur = self[c].namespace
      end
      nil
    end

    def memory_stats
      member_sites = 0
      @types.each do |t|
        t.members.each_value { |sites| member_sites += sites.size }
      end
      reflected = 0
      @reflected_def_bodies.each_value { |h| reflected += h.size }
      exp = @expansions.memory_stats
      {
        types:                  @types.size,
        member_sites:           member_sites,
        reflected_def_bodies:   reflected,
        constant_values:        @constant_values.size,
        ancestors_cache:        @ancestors_cache.size,
        expansions:             exp[:expansions],
        expansion_cached_trees: exp[:cached_trees],
        expansion_text_bytes:   exp[:text_bytes],
      }
    end

    def [](id : TypeId) : TypeInfo
      @types[id.value]
    end

    # Item positions moved in place (`Item#move_to`); drops what caches
    # them and realigns enum-derived items with their anchors. Declarations
    # are unchanged, so lookups stay valid.
    def positions_changed : Nil
      @namespace_sites = nil
      @enum_derived.each do |(anchor, derived)|
        range = anchor.kind.enum? ? TextRange.new(anchor.range.start, anchor.name_range.end) : anchor.name_range
        derived.move_range_to(range, anchor.name_range)
      end
    end

    # True when *item* carries a `@[Flags]` or `@[::Flags]` annotation.
    def self.flags_annotation?(item : Items::Item) : Bool
      item.annotations.any? do |a|
        s = a.strip
        s == "Flags" || s == "::Flags"
      end
    end

    def flags_enum?(id : TypeId) : Bool
      self[id].flags_enum?
    end

    def enum_derived?(item : Items::Item) : Bool
      @enum_derived_ids.includes?(item.object_id)
    end

    # Remember a real-file `def` whose source text a macro reflected.
    # Expansion output is not file text, so a later
    # body edit there is not tracked here.
    def record_reflected_def(site : Site, node : Syntax::Node) : Nil
      return if site.item.expansion
      return unless site.item.kind.def?
      return unless node.kind.method_def? || node.kind.abstract_method_def?
      bucket = (@reflected_def_bodies[site.file] ||= {} of TextRange => UInt64)
      bucket[site.item.range] = StableHash.hash(node.text)
    end

    # Clears all derived lookup and hierarchy caches.
    def invalidate_caches : Nil
      @ancestors_cache.clear
      clear_path_cache
      @subtypes_index = nil
      @namespace_sites = nil
      @annotation_digest_cache.clear
    end

    private def clear_path_cache : Nil
      @path_cache.clear
      @path_cache_segments.clear
      @path_cache_froms.clear
    end

    private def record_segments(text : String, dest : Set(String)) : Nil
      DefMap.strip_generics(text).lchop("::").split("::") do |seg|
        dest << seg unless seg.empty?
      end
    end

    # Declares or reopens a single namespace/alias/typedef item without
    # recursing into its includes, extends, or children. Used by
    # program-order builders that walk statements incrementally.
    def declare_namespace(file : FileId, item : Items::Item, ns : TypeId = PROGRAM) : TypeId
      prev_types = @types.size
      target = register_namespace(file, item, ns)
      @namespace_sites = nil
      @annotation_digest_cache.clear unless item.annotations.empty?
      new_count = @types.size - prev_types
      has_super = !!(item.header.try(&.superclass) || item.kind.type_def?)
      # An implicit intermediate namespace (`class A::B` before `class A`)
      # upgrades its kind on its first real declaration, which can add an
      # implicit superclass (`Reference`/`Struct`/`Enum`).
      upgraded_implicit = new_count == 0 && self[target].sites.size == 1

      if item.kind.alias? || upgraded_implicit
        @ancestors_cache.clear
        clear_path_cache
        @subtypes_index = nil
        @annotation_digest_cache.clear
      elsif new_count > 0
        affects_hierarchy = false
        affects_paths = false
        (prev_types...@types.size).each do |i|
          t = @types[i]
          if @ref_segments.includes?(t.name) || BUILTIN_SUPERCLASS_NAMES.includes?(t.full_name)
            affects_hierarchy = true
          end
          affects_paths = true if @path_cache_segments.includes?(t.name)
        end
        if affects_hierarchy
          @ancestors_cache.clear
          clear_path_cache
          @subtypes_index = nil
          @annotation_digest_cache.clear
        else
          if affects_paths
            clear_path_cache
            @annotation_digest_cache.clear
          end
          if idx = @subtypes_index
            (prev_types...@types.size).each do |i|
              add_subtypes_edges(idx, @types[i])
            end
          end
        end
      elsif has_super
        @ancestors_cache.clear
        clear_path_cache
        @subtypes_index = nil
        @annotation_digest_cache.clear
      end
      target
    end

    # Appends an `include` reference on *ns* and clears affected caches.
    def add_include(ns : TypeId, path : String, site : Site) : Nil
      self[ns].include_refs << {path, site}
      record_segments(path, @ref_segments)
      info = self[ns]
      if ns != PROGRAM && info.types.empty? &&
         !@ref_segments.includes?(info.name) &&
         !BUILTIN_SUPERCLASS_NAMES.includes?(info.full_name)
        @ancestors_cache.delete(ns)
        if @path_cache_froms.includes?(ns) || @path_cache_segments.includes?(info.name)
          clear_path_cache
          @annotation_digest_cache.clear
        end
        if idx = @subtypes_index
          add_subtypes_edges(idx, info)
        end
      else
        @ancestors_cache.clear
        clear_path_cache
        @subtypes_index = nil
        @annotation_digest_cache.clear
      end
    end

    # Appends an `extend` reference on *ns*. `extend` affects only metaclass
    # lookups (`#extends`, `#lookup_class_member`), not `#ancestors`,
    # `#lookup_path`, or `#subtypes`.
    # Resolves *path* immediately in program order when possible so an
    # unqualified `extend ClassMethods` emitted by a `macro included` hook is
    # not later shadowed by a second included module's `ClassMethods`.
    def add_extend(ns : TypeId, path : String, site : Site) : Nil
      resolved = if path == "self"
                   ns
                 elsif ns == PROGRAM
                   program_path(path, file: site.file)
                 else
                   lookup_path(path, ns, file: site.file)
                 end
      self[ns].extend_refs << {path, site, resolved}
      record_segments(path, @ref_segments)
    end

    # Owning type of a non-type member declared lexically inside *ns*.
    # `def Foo.bar` (receiver != "self") resolves `Foo` from *ns* (following
    # aliases and scoped/global paths, matching Crystal), falling back to *ns*.
    def member_owner(ns : TypeId, item : Items::Item, file : FileId? = nil) : TypeId
      if item.kind.def? && (recv = item.signature.try(&.receiver)) && recv != "self"
        return lookup_path(recv, ns, file: file) || ns
      end
      ns
    end

    # Adds a single non-type member item to *ns* (or to its resolved explicit
    # receiver for `def Foo.bar`). Enum member constants immediately receive
    # their compiler-defined predicate (`#{name.underscore}? : Bool`) in
    # program order, matching `TopLevelVisitor#visit_enum_member`.
    def add_member(ns : TypeId, file : FileId, item : Items::Item) : Nil
      owner = member_owner(ns, item, file)
      self[owner].members[member_key(item)] << Site.new(file, item)
      if owner != ns
        @member_owners[item.object_id] = owner
        if item.expansion.nil? && (item.origin.source? || item.exact_source?) && item.name_range.start <= item.range.end
          @explicit_def_sites << {file, item, owner}
          @namespace_sites = nil
        end
      elsif self[owner].kind.enum? && item.kind.constant?
        register_enum_predicate(owner, file, item)
      end
    end

    # Completes the first declaration of a `@[Flags]` enum by adding compiler-
    # generated `None` (+ `none?`) and `All` (without `all?`) unless already
    # declared, matching `TopLevelVisitor#visit(EnumDef)` (`unless existed`).
    def finalize_enum_declaration(id : TypeId, file : FileId, enum_item : Items::Item) : Nil
      info = self[id]
      return unless info.kind.enum? && info.flags_enum?
      header_range = TextRange.new(enum_item.range.start, enum_item.name_range.end)
      unless has_direct_constant?(info, "None")
        none_const = Items::Item.new(
          Items::ItemKind::Constant, "None", header_range, enum_item.name_range,
          origin: Items::Origin::Macro, conditions: enum_item.conditions.dup, detail: "0", order: enum_item.order,
        )
        add_enum_derived(info, file, enum_item, none_const)

        sig = Items::Signature.new([] of Items::Param, "Bool", [] of String, nil, false, false, nil)
        none_pred = Items::Item.new(
          Items::ItemKind::Def, "none?", header_range, enum_item.name_range,
          origin: Items::Origin::Macro, conditions: enum_item.conditions.dup, signature: sig, order: enum_item.order,
        )
        add_enum_derived(info, file, enum_item, none_pred)
      end
      unless has_direct_constant?(info, "All")
        all_const = Items::Item.new(
          Items::ItemKind::Constant, "All", header_range, enum_item.name_range,
          origin: Items::Origin::Macro, conditions: enum_item.conditions.dup, order: enum_item.order,
        )
        add_enum_derived(info, file, enum_item, all_const)
      end
    end

    private def register_enum_predicate(owner : TypeId, file : FileId, member : Items::Item) : Nil
      info = self[owner]
      in_lib = info.namespace.try { |p| self[p].kind.lib? } || false
      # Non-lib `@[Flags]` forbids redefining `All`; `lib` `@[Flags]` permits
      # explicit `All` and defines `all?` for it (`top_level_visitor.cr:806`).
      return if info.flags_enum? && !in_lib && member.name == "All"

      pred_name = "#{member.name.underscore}?"
      pred_doc = if member.doc.try(&.starts_with?(":nodoc:"))
                   ":nodoc:"
                 else
                   "Returns `true` if this enum value #{info.flags_enum? ? "contains" : "equals"} `#{member.name}`"
                 end
      sig = Items::Signature.new([] of Items::Param, "Bool", [] of String, nil, false, false, nil)
      pred = Items::Item.new(
        Items::ItemKind::Def, pred_name, member.name_range, member.name_range,
        origin: Items::Origin::Macro, doc: pred_doc, conditions: member.conditions.dup,
        signature: sig, order: member.order,
      )
      add_enum_derived(info, file, member, pred)
    end

    private def add_enum_derived(info : TypeInfo, file : FileId, anchor : Items::Item, derived : Items::Item) : Nil
      info.members[member_key(derived)] << Site.new(file, derived)
      @enum_derived << {anchor, derived}
      @enum_derived_ids << derived.object_id
    end

    private def has_direct_constant?(info : TypeInfo, name : String) : Bool
      !!info.members[name]?.try(&.any?(&.item.kind.constant?))
    end

    # Inserts a non-type member item into *ns* (or its resolved explicit receiver)
    # in source order for *file*, keeping same-file overloads aligned with a full
    # rebuild (`Docs#previous_overload_doc`).
    def insert_member(ns : TypeId, file : FileId, item : Items::Item) : Nil
      owner = member_owner(ns, item, file)
      sites = self[owner].members[member_key(item)]
      site = Site.new(file, item)
      last_le = nil.as(Int32?)
      first_file = nil.as(Int32?)
      sites.each_with_index do |s, i|
        next unless s.file == file
        first_file ||= i
        last_le = i if s.item.range.start <= item.range.start
      end
      if idx = last_le
        sites.insert(idx + 1, site)
      elsif idx = first_file
        sites.insert(idx, site)
      else
        sites << site
      end
      if owner != ns
        @member_owners[item.object_id] = owner
        if item.expansion.nil? && (item.origin.source? || item.exact_source?) && item.name_range.start <= item.range.end
          @explicit_def_sites << {file, item, owner}
          @namespace_sites = nil
        end
      end
    end

    # Removes a previously added member *item* belonging to *file* from *ns*
    # (matched by `Item` object identity so same-name overloads stay intact).
    def remove_member(ns : TypeId, file : FileId, item : Items::Item) : Nil
      owner = @member_owners.delete(item.object_id) || member_owner(ns, item, file)
      key = member_key(item)
      if sites = self[owner].members[key]?
        sites.reject! { |s| s.file == file && s.item.same?(item) }
        self[owner].members.delete(key) if sites.empty?
      end
    end

    # Redirected owner of *site* when it was an explicit-receiver `def`
    # attached to a different type than its lexical namespace, else nil.
    def member_owner_of(site : Site) : TypeId?
      @member_owners[site.item.object_id]?
    end

    # Owning type of *site* (resolved receiver for `def Foo.bar`, else
    # the lexical namespace enclosing *site*).
    def owner_of(site : Site) : TypeId
      @member_owners[site.item.object_id]? || namespace_at(site.file, site.item.range.start)
    end

    private def register_namespace(file : FileId, item : Items::Item, ns : TypeId) : TypeId
      site = Site.new(file, item)
      target = declare_type(file, item, ns)
      info = self[target]
      info.sites << site
      info.private_type = true if item.visibility.private?
      if info.kind.enum? && info.sites.size == 1 && DefMap.flags_annotation?(item)
        info.flags_enum = true
      end
      if h = item.header
        if info.type_params.empty?
          info.type_params.concat(h.type_params)
          info.splat_index = h.splat_index
        end
        h.superclass.try do |s|
          info.superclass_refs << {s, site}
          record_segments(s, @ref_segments)
        end
      end
      # A `lib` typedef acts as a subtype of its target: calls find the
      # target's methods (with `self` = the typedef), and it matches
      # the target's restrictions.
      if item.kind.type_def? && (d = item.detail)
        td = DefMap.typedef_target(d)
        info.superclass_refs << {td, site}
        record_segments(td, @ref_segments)
      elsif item.kind.alias? && (d = item.detail)
        record_segments(d, @ref_segments)
      end
      target
    end

    # Class-level defs (`def self.x`) live under a distinct key.
    def self.member_key(name : String, class_level : Bool) : String
      class_level ? "self.#{name}" : name
    end

    private def member_key(item : Items::Item) : String
      sig = item.signature
      DefMap.member_key(item.name, !!(sig && sig.receiver))
    end

    # Finds or creates the type for a declaration. `class A::B` inside `X`
    # declares B under `X::A` (compiler resolves `A` from X outwards; we
    # create intermediate namespaces when missing). Top-level single-segment
    # non-global `private` types live in `@file_types[file]` (Crystal's
    # per-file `FileModule`) rather than `PROGRAM.types`.
    private def declare_type(file : FileId, item : Items::Item, ns : TypeId) : TypeId
      h = item.header
      # Alias items carry the full path in their name, with no class
      # header. Resolve both forms through the same namespace walk.
      if item.kind.alias? && item.name.includes?("::")
        path = item.name.split("::", remove_empty: true)
        global = item.name.starts_with?("::")
      else
        path = h ? h.path : [item.name]
        global = !!(h && h.global)
      end
      if ns == PROGRAM && item.visibility.private? && !global && path.size == 1
        return file_child_type(file, path[0], TypeKind.from(item.kind))
      end
      cur = global ? PROGRAM : ns
      path.each_with_index do |seg, i|
        last = i == path.size - 1
        if i == 0 && !last
          cur = lookup_path_item(
            seg, cur,
            lookup_self: true,
            lookup_in_namespace: true,
            file: global ? nil : file,
            include_private: true,
          ) || child_type(cur, seg, TypeKind::Module)
        else
          kind = last ? TypeKind.from(item.kind) : TypeKind::Module
          cur = child_type(cur, seg, kind, declaring: last)
        end
      end
      cur
    end

    private def file_child_type(file : FileId, name : String, kind : TypeKind) : TypeId
      bucket = (@file_types[file] ||= {} of String => TypeId)
      if found = bucket[name]?
        info = self[found]
        info.kind = kind if info.sites.empty?
        return found
      end
      id = TypeId.new(@types.size)
      info = TypeInfo.new(id, kind, name, name, PROGRAM)
      info.private_type = true
      info.private_file = file
      @types << info
      bucket[name] = id
      id
    end

    private def child_type(ns : TypeId, name : String, kind : TypeKind, declaring = false) : TypeId
      parent = self[ns]
      if found = parent.types[name]?
        info = self[found]
        info.kind = kind if declaring && info.sites.empty? && !info.intrinsic?
        return found
      end
      begin
        id = TypeId.new(@types.size)
        full = parent.full_name.empty? ? name : "#{parent.full_name}::#{name}"
        @types << TypeInfo.new(id, kind, name, full, ns)
        parent.types[name] = id
        id
      end
    end

    # -- lookup ---------------------------------------------------------------

    # Resolves a type path as written (e.g. `Foo::Bar`, `::IO`, `Array(T)`)
    # from the namespace *from*. Generic arguments are ignored.
    # When *file* is given and *text* is not globally rooted (`::...`),
    # top-level file-private types of *file* are checked before `PROGRAM`.
    @path_cache = {} of {String, TypeId, FileId?} => TypeId?

    def lookup_path(text : String, from : TypeId = PROGRAM, *, file : FileId? = nil, include_private : Bool = false) : TypeId?
      if include_private
        return lookup_path_uncached(text, from, file: file, include_private: true)
      end
      cache_file = (file && !text.starts_with?("::") && @file_types.has_key?(file)) ? file : nil
      key = {text, from, cache_file}
      @path_cache.fetch(key) do
        res = lookup_path_uncached(text, from, file: cache_file, include_private: false)
        @path_cache[key] = res
        @path_cache_froms << from
        record_segments(text, @path_cache_segments)
        res
      end
    end

    private def lookup_path_uncached(text : String, from : TypeId, *, file : FileId? = nil, include_private : Bool = false) : TypeId?
      lookup_path_raw(text, from, file: file, include_private: include_private).try { |id| resolve_alias(id) }
    end

    # Like `lookup_path`, but an alias stays the alias (navigation: the
    # user wrote `Env`, not `Hash(String, String)`).
    def lookup_path_raw(text : String, from : TypeId = PROGRAM, *, file : FileId? = nil, include_private : Bool = false) : TypeId?
      path = DefMap.strip_generics(text)
      global = path.starts_with?("::")
      names = path.lchop("::").split("::")
      return nil if names.empty? || names.any?(&.empty?)
      cur = global ? PROGRAM : from
      lookup_file = global ? nil : file
      names.each_with_index do |name, i|
        first = i == 0
        # An alias in the middle of a path stands for its target
        # (`ADI::Register` with `alias ADI = Athena::DependencyInjection`).
        cur = resolve_alias(cur) unless first
        cur = lookup_path_item(
          name, cur,
          lookup_self: first,
          lookup_in_namespace: first,
          file: first ? lookup_file : nil,
          include_private: first || include_private,
        ) || return nil
      end
      cur
    end

    def lookup_path_item(
      name : String,
      from : TypeId,
      *,
      lookup_self : Bool,
      lookup_in_namespace : Bool,
      file : FileId? = nil,
      include_private : Bool = true,
    ) : TypeId?
      if from == PROGRAM && file
        if found = @file_types[file]?.try(&.[name]?)
          return found
        end
      end
      info = self[from]
      if found = info.types[name]?
        return (include_private || !self[found].private_type?) ? found : nil
      end
      return from if lookup_self && from != PROGRAM && info.name == name
      ancestors(from).each do |anc|
        next if anc == from
        if found = self[anc].types[name]?
          return (include_private || !self[found].private_type?) ? found : nil
        end
      end
      if lookup_in_namespace && (ns = info.namespace)
        return lookup_path_item(
          name, ns,
          lookup_self: false,
          lookup_in_namespace: true,
          file: file,
          include_private: include_private,
        )
      end
      nil
    end

    # The namespace whose constant *name* a bare reference (`Log` in an
    # expression) means, when it is found before any same-named type in the
    # scope walk from *from* outward (like the compiler: `Steam::Log = ...`
    # shadows `::Log` inside `Steam`). Nil for paths, or when a type wins.
    def shadowing_constant_owner(name : String, from : TypeId, *, file : FileId? = nil) : TypeId?
      return nil if name.includes?("::") || name.includes?('(')
      cur = from.as(TypeId?)
      first = true
      while c = cur
        if c == PROGRAM
          if file
            return nil if @file_types[file]?.try(&.has_key?(name))
            if self[PROGRAM].members[name]?.try(&.any? { |s| s.item.kind.constant? && s.item.visibility.private? && s.file == file })
              return PROGRAM
            end
          end
          return nil if lookup_path_item(name, PROGRAM, lookup_self: false, lookup_in_namespace: false)
          return PROGRAM if lookup_constant_site(PROGRAM, name, file: nil)
          return nil
        end
        return nil if lookup_path_item(name, c, lookup_self: first, lookup_in_namespace: false)
        return c if lookup_constant_site(c, name)
        first = false
        cur = self[c].namespace
      end
      nil
    end

    # Follows `alias A = B` to B when B resolves.
    def resolve_alias(id : TypeId, depth = 0) : TypeId
      info = self[id]
      return id unless info.kind.alias? && depth < 8
      site = info.sites.first? || return id
      target = site.item.detail || return id
      ns = info.namespace || PROGRAM
      found = lookup_path(target, ns, file: site.file)
      found && found != id ? resolve_alias(found, depth + 1) : id
    end

    # Superclass, if declared and resolvable.
    def superclass(id : TypeId) : TypeId?
      info = self[id]
      ns = info.namespace || PROGRAM
      info.superclass_refs.each do |(text, site)|
        if found = lookup_path(text, ns, file: site.file)
          return found unless found == id
        end
      end
      implicit_superclass(info)
    end

    # Superclasses the compiler wires up itself (program.cr) rather than in
    # source: Object > Reference / Value > Struct, Number, Enum, ...
    BUILTIN_SUPERCLASSES = {
      "Reference" => "Object", "Value" => "Object", "Struct" => "Value", "Number" => "Value",
      "Int" => "Number", "Float" => "Number", "Nil" => "Value", "Bool" => "Value", "Char" => "Value",
      "Symbol" => "Value", "Class" => "Value", "Pointer" => "Struct", "Tuple" => "Struct", "NamedTuple" => "Struct",
      "StaticArray" => "Struct", "Proc" => "Struct", "Enum" => "Value", "Union" => "Value",
      "Int8" => "Int", "Int16" => "Int", "Int32" => "Int", "Int64" => "Int", "Int128" => "Int",
      "UInt8" => "Int", "UInt16" => "Int", "UInt32" => "Int", "UInt64" => "Int", "UInt128" => "Int",
      "Float32" => "Float", "Float64" => "Float", "String" => "Reference",
    }

    BUILTIN_SUPERCLASS_NAMES = Set{"Object", "Reference", "Value", "Struct", "Number", "Int", "Float", "Enum"}

    private def implicit_superclass(info : TypeInfo) : TypeId?
      return nil if info.private_file.nil? && info.full_name == "Object"
      name = if info.private_file.nil? && (builtin = BUILTIN_SUPERCLASSES[info.full_name]?)
               builtin
             else
               case info.kind
               when .class?  then "Reference"
               when .struct? then "Struct"
               when .enum?   then "Enum"
               else               nil
               end
             end
      return nil unless name && (info.private_file || info.full_name != name)
      found = program.types[name]?
      found == info.id ? nil : found
    end

    # Included modules, resolved, in declaration order.
    def includes(id : TypeId) : Array(TypeId)
      info = self[id]
      if id == PROGRAM
        # Top-level `include M`: resolve M among the program's own types
        # (`lookup_path` from the program would ask for the program's
        # ancestors, i.e. this list, and stop at the cycle guard).
        return info.include_refs.compact_map { |(text, site)| program_path(text, file: site.file) }.uniq
      end
      ns = info.namespace || PROGRAM
      info.include_refs.compact_map do |(text, site)|
        lookup_path(text, id, file: site.file) || lookup_path(text, ns, file: site.file)
      end.uniq
    end

    # `Foo::Bar` from the top level without the program's includes.
    private def program_path(text : String, *, file : FileId? = nil) : TypeId?
      path = DefMap.strip_generics(text)
      global = path.starts_with?("::")
      names = path.lchop("::").split("::")
      return nil if names.empty? || names.any?(&.empty?)
      cur = PROGRAM
      names.each_with_index do |n, i|
        if i == 0 && !global && file && (priv = @file_types[file]?.try(&.[n]?))
          cur = priv
        else
          cur = self[resolve_alias(cur)].types[n]? || return nil
          return nil if i > 0 && self[cur].private_type?
        end
      end
      resolve_alias(cur)
    end

    # Extended modules; `extend self` resolves to the type itself.
    def extends(id : TypeId) : Array(TypeId)
      info = self[id]
      info.extend_refs.compact_map do |(text, site, resolved)|
        next resolve_alias(resolved) if resolved
        next id if text == "self"
        id == PROGRAM ? program_path(text, file: site.file) : lookup_path(text, id, file: site.file)
      end.uniq
    end

    # *id* followed by its superclass chain, nearest first (excludes included modules).
    def superclass_chain(id : TypeId) : Array(TypeId)
      ids = [] of TypeId
      seen = Set(TypeId).new
      cur = id.as(TypeId?)
      while cur && seen.add?(cur)
        ids << cur
        cur = superclass(cur)
      end
      ids
    end

    # Linearised ancestors, nearest first, starting with *id* itself:
    # included modules (last included first) precede the superclass chain,
    # like Crystal's method lookup.
    def ancestors(id : TypeId) : Array(TypeId)
      if cached = @ancestors_cache[id]?
        return cached
      end
      # Guard against cycles while computing.
      @ancestors_cache[id] = [id]
      result = [id]
      seen = Set{id}
      add = ->(t : TypeId) do
        ancestors(t).each { |a| result << a if seen.add?(a) }
      end
      includes(id).reverse_each { |m| add.call(m) }
      if sup = superclass(id)
        add.call(sup)
      end
      @ancestors_cache[id] = result
    end

    @subtypes_index : Hash(TypeId, Array(TypeId))? = nil

    # Direct subclasses / includers (for type hierarchy).
    def subtypes(id : TypeId) : Array(TypeId)
      index = @subtypes_index ||= begin
        h = Hash(TypeId, Array(TypeId)).new { |hh, k| hh[k] = [] of TypeId }
        @types.each { |t| add_subtypes_edges(h, t) }
        h
      end
      index[id]? || [] of TypeId
    end

    private def add_subtypes_edges(idx : Hash(TypeId, Array(TypeId)), t : TypeInfo) : Nil
      return if t.kind.alias? || t.kind.type_def? || t.id == PROGRAM
      parents = includes(t.id)
      superclass(t.id).try { |sup| parents << sup }
      parents.uniq.each do |p|
        next if p == t.id
        bucket = idx[p]
        bucket << t.id unless bucket.includes?(t.id)
      end
    end

    # Any site declares the type `abstract`, or it is an abstract compiler intrinsic.
    def abstract?(id : TypeId) : Bool
      info = self[id]
      info.intrinsic_abstract? || info.sites.any? { |s| s.item.header.try(&.is_abstract) || false }
    end

    # Whether code inside *scope* can call a `protected` method owned by
    # *owner* (Crystal's `Type#has_protected_access_to?`, `types.cr:325-366`):
    # same type, either implements the other (`ancestors`), or *scope* (or any
    # of its ancestors) shares a top-level namespace with *owner*.
    # Generic arguments and metaclasses are already stripped on `TypeId`.
    def has_protected_access_to?(scope : TypeId, owner : TypeId) : Bool
      scope = resolve_alias(scope)
      owner = resolve_alias(owner)
      return true if scope == owner
      return true if ancestors(scope).includes?(owner)
      return true if ancestors(owner).includes?(scope)
      same_namespace?(scope, owner)
    end

    # Whether *scope* (or any ancestor of *scope*) shares a top-level
    # namespace below `PROGRAM` with *owner* (Crystal's `Type#same_namespace?`).
    def same_namespace?(scope : TypeId, owner : TypeId) : Bool
      owner_ns = top_namespace(owner)
      ancestors(scope).any? { |a| top_namespace(a) == owner_ns }
    end

    # Outermost namespace of *id* below `PROGRAM`, or its declaring `FileId`
    # when rooted in a top-level file-private type (mirroring Crystal's
    # per-file `FileModule`).
    private def top_namespace(id : TypeId) : TypeId | FileId
      cur = resolve_alias(id)
      return PROGRAM if cur == PROGRAM
      while (ns = self[cur].namespace) && ns != PROGRAM
        cur = ns
      end
      self[cur].private_file || cur
    end

    # Every type that has *id* as an ancestor (excluding *id*), breadth first.
    def descendants(id : TypeId) : Array(TypeId)
      seen = Set{id}
      result = [] of TypeId
      queue = [id]
      while cur = queue.shift?
        subtypes(cur).each do |s|
          next unless seen.add?(s)
          result << s
          queue << s
        end
      end
      result
    end

    # The namespace enclosing a byte offset of a file: the innermost type
    # whose site in *file* covers *offset*.
    def namespace_at(file : FileId, offset : UInt32) : TypeId
      best = PROGRAM
      best_size = UInt32::MAX
      namespace_sites(file).each do |(range, id)|
        next unless range.touches?(offset)
        if range.size < best_size
          best, best_size = id, range.size
        end
      end
      best
    end

    @namespace_sites : Hash(FileId, Array({TextRange, TypeId}))? = nil

    # Namespace declaration ranges per file (built on first use).
    private def namespace_sites(file : FileId) : Array({TextRange, TypeId})
      index = @namespace_sites ||= begin
        h = Hash(FileId, Array({TextRange, TypeId})).new { |hh, k| hh[k] = [] of {TextRange, TypeId} }
        @types.each do |t|
          next if t.kind.alias? || t.kind.type_def?
          t.sites.each { |site| h[site.file] << {site.item.range, t.id} }
        end
        @expansions.expansions.each do |exp|
          exp.mapped_namespaces.each do |(f, r, tid)|
            h[f] << {r, tid}
          end
        end
        @explicit_def_sites.each do |(f, item, owner)|
          if item.name_range.start <= item.range.end
            h[f] << {TextRange.new(item.name_range.start, item.range.end), owner}
          end
        end
        h
      end
      index[file]? || [] of {TextRange, TypeId}
    end

    # Types declared (or reopened) in *file* (namespaces only).
    def types_in(file : FileId) : Array(TypeId)
      namespace_sites(file).map(&.[1]).uniq
    end

    # All type declarations (including `alias` and `type_def`) with a site in *file*.
    def declared_types_in(file : FileId) : Array(TypeId)
      result = [] of TypeId
      @types.each do |t|
        next if t.id == PROGRAM
        result << t.id if t.sites.any? { |s| s.file == file }
      end
      result
    end

    # Members named *name* visible on *id*, nearest ancestor first.
    def lookup_member(id : TypeId, name : String) : Array(Site)
      result = [] of Site
      ancestors(id).each do |anc|
        if sites = self[anc].members[name]?
          result.concat(sites)
        end
      end
      result
    end

    # Class-side members named *name* visible on *id*'s metaclass, nearest first,
    # returning `{site, owner}`: `self.` members on each type in `superclass_chain(id)`,
    # followed by instance members of each module `extend`ed on that type (last
    # extended first) and that module's `ancestors`.
    def lookup_class_member(id : TypeId, name : String) : Array({Site, TypeId})
      result = [] of {Site, TypeId}
      self_key = "self.#{name}"
      superclass_chain(id).each do |tid|
        if sites = self[tid].members[self_key]?
          sites.each { |s| result << {s, tid} }
        end
        extends(tid).reverse_each do |ext|
          ancestors(ext).each do |anc|
            if sites = self[anc].members[name]?
              sites.each { |s| result << {s, anc} }
            end
          end
        end
      end
      result
    end

    # Nearest ancestor (starting at *owner*) declaring a constant named *name*,
    # returning `{declaring_type_id, site}`, respecting file-private scoping on
    # `PROGRAM` and namespace-private visibility.
    def lookup_constant_site(owner : TypeId, name : String, *, file : FileId? = nil, include_private : Bool = true) : {TypeId, Site}?
      ancestors(owner).each do |anc|
        if anc == PROGRAM
          if site = direct_constant_site(PROGRAM, name, file: file, include_private: include_private)
            return {PROGRAM, site}
          end
        elsif sites = self[anc].members[name]?
          if site = sites.find(&.item.kind.constant?)
            return (include_private || !site.item.visibility.private?) ? {anc, site} : nil
          end
        end
      end
      nil
    end

    # Constant named *name* declared directly on *owner* (no ancestor lookup),
    # respecting file-private scoping on `PROGRAM` and namespace-private visibility.
    def direct_constant_site(owner : TypeId, name : String, *, file : FileId? = nil, include_private : Bool = true) : Site?
      sites = self[owner].members[name]? || return nil
      if owner == PROGRAM
        if file
          if priv = sites.find { |s| s.item.kind.constant? && s.item.visibility.private? && s.file == file }
            return priv
          end
        end
        return sites.find { |s| s.item.kind.constant? && !s.item.visibility.private? }
      end
      site = sites.find(&.item.kind.constant?) || return nil
      (include_private || !site.item.visibility.private?) ? site : nil
    end

    # The target of `type T = ...` in a `lib` in Crystal form: `X*` →
    # `Pointer(X)`, `X[N]` → `StaticArray(X, N)`, `A, B -> C` →
    # `Proc(A, B, C)`; a name stays as written.
    def self.typedef_target(text : String) : String
      t = text.strip
      while t.starts_with?('(') && t.ends_with?(')') && closing_paren(t, 0) == t.size - 1
        t = t[1...-1].strip
      end
      if arrow = top_level_index(t, "->")
        args = t[0...arrow].split(',').map(&.strip).reject(&.empty?).map { |a| typedef_target(a) }
        ret = t[arrow + 2..].strip
        args << (ret.empty? ? "Void" : typedef_target(ret))
        "Proc(#{args.join(", ")})"
      elsif t.ends_with?('*')
        "Pointer(#{typedef_target(t[0...-1])})"
      elsif (open = matching_open_bracket(t)) && open > 0 && !(len = t[(open + 1)...-1].strip).empty?
        "StaticArray(#{typedef_target(t[0...open])}, #{len})"
      else
        t
      end
    end

    private def self.matching_open_bracket(text : String) : Int32?
      return nil unless text.ends_with?(']')
      depth = 0
      i = text.size - 1
      while i >= 0
        c = text[i]
        if c == ']'
          depth += 1
        elsif c == '['
          depth -= 1
          return i if depth == 0
        end
        i -= 1
      end
      nil
    end

    private def self.closing_paren(text : String, open : Int32) : Int32?
      depth = 0
      text.each_char_with_index do |c, i|
        next if i < open
        depth += 1 if c == '('
        depth -= 1 if c == ')'
        return i if depth == 0
      end
      nil
    end

    private def self.top_level_index(text : String, needle : String) : Int32?
      depth = 0
      text.each_char_with_index do |c, i|
        case c
        when '(' then depth += 1
        when ')' then depth -= 1
        else          return i if depth == 0 && text[i..].starts_with?(needle)
        end
      end
      nil
    end

    # Removes generic arguments: `Array(Int32)` → `Array`, `Foo::Bar(T)::Baz`
    # → `Foo::Bar::Baz`; trailing `?`, `*`, `.class` are dropped.
    def self.strip_generics(text : String) : String
      depth = 0
      String.build do |io|
        text.each_char do |c|
          case c
          when '(' then depth += 1
          when ')' then depth -= 1
          else          io << c if depth == 0
          end
        end
      end.strip.rchop(".class").rstrip("?*")
    end
  end
end
