require "../../../src/opal"

module DeclarationPrefix
  include Opal
  include Opal::Semantics

  # Logical occupied bytes. No allocator rounding, spare capacity or hash
  # bucket overhead. Each owner owns its containers, never the Site's Item.
  def self.array_bytes(n : Int32, width : Int32) : Int64
    instance_sizeof(Array(Site)).to_i64 + n.to_i64 * width
  end

  def self.table_bytes(n : Int32, width : Int32) : Int64
    instance_sizeof(Hash(String, TypeId)).to_i64 + n.to_i64 * (sizeof(String) + width)
  end

  # Building appends to site lists and member families. Capture lengths,
  # not aliases into those lists. A family append also detaches the directory
  # that points at the family, even if the number of names did not change.
  class Owner
    getter bytes : Int64
    getter families : Hash(String, Int32)
    @arrays : Array({Int32, Int32})
    @children : Int32

    def initialize(info : TypeInfo)
      @children = info.types.size
      @families = info.members.transform_values(&.size)
      @arrays = [
        {info.sites.size, sizeof(Site)},
        {info.type_params.size, sizeof(String)},
        {info.superclass_refs.size, sizeof({String, Site})},
        {info.include_refs.size, sizeof({String, Site})},
        {info.extend_refs.size, sizeof({String, Site, TypeId?})},
      ]
      @bytes = instance_sizeof(TypeInfo).to_i64 + directory_bytes + child_bytes
      @arrays.each { |n, width| @bytes += DeclarationPrefix.array_bytes(n, width) }
      @families.each_value { |n| @bytes += DeclarationPrefix.array_bytes(n, sizeof(Site)) }
    end

    private def directory_bytes
      DeclarationPrefix.table_bytes(@families.size, sizeof(Array(Site)))
    end

    private def child_bytes
      DeclarationPrefix.table_bytes(@children, sizeof(TypeId))
    end

    def copies(info : TypeInfo)
      copied = 0_i64
      lists = 0
      sizes = {info.sites.size, info.type_params.size, info.superclass_refs.size,
               info.include_refs.size, info.extend_refs.size}
      @arrays.each_with_index do |(n, width), i|
        copied += DeclarationPrefix.array_bytes(n, width) if sizes[i] != n
      end
      copied += child_bytes if info.types.size != @children
      @families.each do |name, n|
        next if info.members[name]?.try(&.size) == n
        copied += DeclarationPrefix.array_bytes(n, sizeof(Site))
        lists += 1
      end
      copied += directory_bytes if lists > 0 || @families.size != info.members.size
      copied += instance_sizeof(TypeInfo) if copied > 0
      {copied, lists}
    end
  end

  class Layout
    getter owners : Array(Owner)
    getter placements = 0_i64
    getter generated = 0_i64
    getter items = 0

    def initialize(map : DefMap)
      @owners = map.types.map { |info| Owner.new(info) }
      # Only installed expansion objects and cloned items. Text, spans,
      # signatures and read arrays can already belong to the expansion cache.
      seen = Set(UInt64).new
      map.expansions.expansions.each do |exp|
        @placements += instance_sizeof(Expansion)
        @placements += DeclarationPrefix.array_bytes(exp.root_items.size, sizeof(Items::Item))
        @placements += DeclarationPrefix.array_bytes(exp.mapped_namespaces.size, sizeof({FileId, TextRange, TypeId}))
        exp.root_items.each do |item|
          count_item(item, seen)
          item.each_descendant { |child| count_item(child, seen) }
        end
      end
    end

    private def count_item(item, seen)
      return unless seen.add?(item.object_id)
      @items += 1
      @generated += instance_sizeof(Items::Item)
      @generated += DeclarationPrefix.array_bytes(item.children.size, sizeof(Items::Item))
      @generated += DeclarationPrefix.array_bytes(item.annotations.size, sizeof(String))
      @generated += DeclarationPrefix.array_bytes(item.conditions.size, sizeof(Items::Cond))
      @generated += DeclarationPrefix.array_bytes(item.mixins.size, sizeof(Items::Mixin))
      @generated += DeclarationPrefix.array_bytes(item.macro_calls.size, sizeof(Items::MacroCall))
      @generated += DeclarationPrefix.array_bytes(item.inline_macros.size, sizeof(Items::InlineMacro))
    end

    def projection(map : DefMap)
      owners = 0
      families = 0
      detached = 0_i64
      @owners.each_with_index do |owner, i|
        bytes, lists = owner.copies(map.types[i])
        owners += 1 if bytes > 0
        families += lists
        detached += bytes
      end
      slots = DeclarationPrefix.array_bytes(@owners.size, sizeof(TypeInfo))
      {owner_bytes: @owners.sum(&.bytes), placement_bytes: @placements, generated_bytes: @generated,
       generated_items: @items, copied_owners: owners, copied_families: families,
       detached_bytes: detached, slot_bytes: slots}
    end
  end

  # Inspect the complete reachable constant graph, including type hints
  # and interpolation pieces. Never stringify a host or keep a tree alive.
  class Values
    getter counts = Hash(String, Int32).new(0)
    getter trees = Set(UInt64).new
    @seen = Set(UInt64).new
    @active = Set(UInt64).new

    def visit(v : Macros::Value) : Nil
      if @active.includes?(v.object_id)
        @counts["cycle"] += 1
        return
      end
      return unless @seen.add?(v.object_id)
      @active << v.object_id
      case v
      when Macros::NodeV
        @trees << v.node.tree.object_id
        @counts["native_node"] += 1
      when Macros::MetaVarV, Macros::TypeNodeV
        @counts["host_bound"] += 1
      when Macros::ArrV, Macros::TupV
        @counts["container"] += 1
        v.elems.each { |e| visit(e) }
        if v.is_a?(Macros::ArrV)
          v.of.try { |e| visit(e) }
          v.name.try { |e| visit(e) }
        end
      when Macros::HashV
        @counts["container"] += 1
        v.entries.each { |e| visit(e.key); visit(e.value) }
        v.of.try { |e| visit(e.key); visit(e.value) }
      when Macros::NTupV
        @counts["container"] += 1
        v.entries.each { |e| visit(e.value) }
      when Macros::RangeV
        @counts["container"] += 1
        visit(v.from)
        visit(v.to)
      when Macros::StringInterpV
        @counts["container"] += 1
        v.pieces.each { |e| visit(e) if e.is_a?(Macros::Value) }
      when Macros::NilV, Macros::NopV, Macros::BoolV, Macros::NumV, Macros::CharV,
           Macros::SymV, Macros::StrV, Macros::MacroIdV, Macros::RegexV
        @counts["scalar"] += 1
      else
        @counts["unsupported"] += 1
      end
      @active.delete(v.object_id)
    end
  end
end

module DeclarationPrefix
  # Only compare builds against the same index. FileIds are stable there.
  def self.digest(map : DefMap)
    io = StableHash::Hasher.new
    map.types.each do |info|
      io << info.id << info.full_name << info.kind << info.private_file << info.private_type?
      io << info.types << info.type_params << info.splat_index << info.flags_enum?
      info.sites.each { |site| write_site(io, site) }
      info.members.each do |name, sites|
        io << name << '\0'
        sites.each { |site| write_site(io, site) }
      end
      info.superclass_refs.each { |path, site| io << path; write_site(io, site) }
      info.include_refs.each { |path, site| io << path; write_site(io, site) }
      info.extend_refs.each { |path, site, id| io << path << id; write_site(io, site) }
    end
    map.expansions.expansions.each do |exp|
      io << exp.id << exp.owner_ns << exp.parent_id << exp.call_file << exp.call_range
      io << exp.macro_name << exp.text << exp.span_map.segments << exp.mapped_namespaces
    end
    map.constant_values.each { |key, value| io << key << Macros.value_digest(value) }
    io << map.incomplete_types << map.macro_diagnostics << map.stats
    io.finish
  end

  private def self.write_site(io, site)
    item = site.item
    io << site.file << item.range << item.name_range << item.expansion << item.exact_source?
    item.declaration_fingerprint(io, include_children: false)
  end
end
