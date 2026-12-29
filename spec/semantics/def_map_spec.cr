require "../spec_helper"

include Opal
include Opal::Semantics

private def build(files : Hash(String, String), flags = Set{"linux", "unix"}) : DefMap
  map = DefMap.new(flags)
  parser = Syntax::Parser.new
  files.each_with_index do |(_, src), i|
    map.add_file(FileId.new(i.to_u32), Items::Lower.lower(parser.parse(src)))
  end
  map
end

private def name_of(map, id : TypeId?) : String?
  id.try { |i| map[i].full_name }
end

describe DefMap do
  it "follows an alias in the middle of a path, as the compiler does" do
    map = build({"a.cr" => "module Athena::DI\n  annotation Register; end\n  module Inner\n    alias Back = Athena::DI\n  end\nend\nalias ADI = Athena::DI\nalias Twice = ADI\n"})
    name_of(map, map.lookup_path("ADI::Register")).should eq "Athena::DI::Register"
    name_of(map, map.lookup_path_raw("ADI::Register")).should eq "Athena::DI::Register"
    name_of(map, map.lookup_path("Twice::Inner::Back::Register")).should eq "Athena::DI::Register"
    map.lookup_path("ADI::Missing").should be_nil
    # The last segment stays an alias for raw lookups.
    map[map.lookup_path_raw("ADI").not_nil!].kind.alias?.should be_true
  end

  it "merges reopened types across files" do
    map = build({
      "a.cr" => "class Foo\n  def a; end\nend",
      "b.cr" => "class Foo\n  def b; end\nend\nclass Foo::Bar; end",
    })
    foo = map.lookup_path("Foo").not_nil!
    map[foo].sites.size.should eq 2
    map[foo].members.keys.sort.should eq ["a", "b"]
    map[foo].sites.map(&.file.value).should eq [0, 1]
    name_of(map, map.lookup_path("Foo::Bar")).should eq "Foo::Bar"
  end

  it "resolves paths like the compiler: own types, ancestors, enclosing namespaces" do
    map = build({"a.cr" => <<-CR})
      module Outer
        class Helper; end
        class Base
          class Nested; end
        end
        class Sub < Base
          def x; end
        end
        module Deep
          class Leaf; end
        end
      end
      class Helper; end
      CR
    outer = map.lookup_path("Outer").not_nil!
    sub = map.lookup_path("Outer::Sub").not_nil!
    # Enclosing namespace wins over top-level for the first segment.
    name_of(map, map.lookup_path("Helper", sub)).should eq "Outer::Helper"
    # Ancestor types are visible.
    name_of(map, map.lookup_path("Nested", sub)).should eq "Outer::Base::Nested"
    # Global paths start at the top level.
    name_of(map, map.lookup_path("::Helper", sub)).should eq "Helper"
    # Later segments only search the type and its ancestors.
    map.lookup_path("Outer::Leaf").should be_nil
    name_of(map, map.lookup_path("Deep::Leaf", outer)).should eq "Outer::Deep::Leaf"
    # Self-name resolves to the type itself.
    name_of(map, map.lookup_path("Sub", sub)).should eq "Outer::Sub"
    name_of(map, map.lookup_path("Array(Int32)?", sub)).should be_nil
  end

  it "computes ancestors with includes before superclass" do
    map = build({"a.cr" => <<-CR})
      class Reference; end
      module A; end
      module B; include A; end
      class Base; include B; end
      class Child < Base
        include Comparable
      end
      module Comparable; end
      CR
    child = map.lookup_path("Child").not_nil!
    map.ancestors(child).map { |t| map[t].full_name }.should eq ["Child", "Comparable", "Base", "B", "A", "Reference"]
  end

  it "survives include cycles" do
    map = build({"a.cr" => "module A; include B; end\nmodule B; include A; end"})
    map.ancestors(map.lookup_path("A").not_nil!).size.should eq 2
  end

  it "follows aliases and declares nested paths" do
    map = build({"a.cr" => "module M\n  class Impl; end\n  alias Short = Impl\nend\nclass M::Later; end"})
    name_of(map, map.lookup_path("M::Short")).should eq "M::Impl"
    later = map.lookup_path("M::Later").not_nil!
    map[later].namespace.should eq map.lookup_path("M")
  end

  it "upgrades an implicit namespace when the real declaration arrives" do
    map = build({"a.cr" => "class A::B; end", "b.cr" => "class A; end"})
    map[map.lookup_path("A").not_nil!].kind.should eq TypeKind::Class
  end

  it "filters conditional declarations by target flags" do
    src = "{% if flag?(:win32) %}\nclass Win; end\n{% else %}\nclass Posix; end\n{% end %}"
    linux = build({"a.cr" => src})
    linux.lookup_path("Win").should be_nil
    linux.lookup_path("Posix").should_not be_nil
    win = build({"a.cr" => src}, Set{"win32"})
    win.lookup_path("Win").should_not be_nil
  end

  it "finds members through ancestors and separates class methods" do
    map = build({"a.cr" => "class Base\n  def hi; end\n  def self.make; end\nend\nclass Sub < Base; end"})
    sub = map.lookup_path("Sub").not_nil!
    map.lookup_member(sub, "hi").size.should eq 1
    map.lookup_member(sub, "self.make").size.should eq 1
    map.lookup_member(sub, "make").should be_empty
  end

  it "seeds Crystal pre-prelude intrinsic types with zero fabricated sites and merges real reopenings" do
    map = DefMap.new(seed_intrinsics: true)

    int32 = map.lookup_path("Int32").not_nil!
    int_t = map.lookup_path("Int").not_nil!
    num_t = map.lookup_path("Number").not_nil!
    float64 = map.lookup_path("Float64").not_nil!
    arr_t = map.lookup_path("Array").not_nil!
    tup_t = map.lookup_path("Tuple").not_nil!

    map[int32].intrinsic?.should be_true
    map[int32].sites.should be_empty
    map[int32].declaration_sites.should be_empty
    map.abstract?(int32).should be_false
    map.abstract?(int_t).should be_true
    map.abstract?(num_t).should be_true
    map.abstract?(map.lookup_path("Object").not_nil!).should be_true
    map.abstract?(map.lookup_path("Float").not_nil!).should be_true
    map.abstract?(map.lookup_path("Enum").not_nil!).should be_true
    map.ancestors(int32).map { |id| map[id].full_name }.should eq ["Int32", "Int", "Number", "Value", "Object"]
    map.ancestors(float64).map { |id| map[id].full_name }.should eq ["Float64", "Float", "Number", "Value", "Object"]
    map[arr_t].type_params.should eq ["T"]
    map[map.lookup_path("StaticArray").not_nil!].type_params.should eq ["T", "N"]
    # Variadic structural types keep empty type_params matching stdlib source.
    map[tup_t].type_params.should be_empty
    # Void and NoReturn stay outside DefMap for dedicated TypeExprParser/PseudoDocs handling.
    map.lookup_path("Void").should be_nil
    map.lookup_path("NoReturn").should be_nil

    # Reopening in real source merges into the same TypeId and supplies real sites.
    fid = FileId.new(42_u32)
    tree = Items::Lower.lower(Syntax::Parser.new.parse("struct Int32 < Int\n  def +(other : Int32) : Int32; end\nend\n"))
    map.add_file(fid, tree)
    map.lookup_path("Int32").should eq int32
    map[int32].declaration_sites.size.should eq 1
    map[int32].declaration_sites.first.file.should eq fid
    map.lookup_member(int32, "+").size.should eq 1
  end

  it "finds the namespace at an offset" do
    src = "module M\n  class C\n    def x; end\n  end\nend\n"
    map = build({"a.cr" => src})
    map[map.namespace_at(FileId.new(0), src.index!("def x").to_u32)].full_name.should eq "M::C"
    map.namespace_at(FileId.new(0), 0).should eq map.lookup_path("M")
  end

  it "places explicit-receiver defs on the resolved target type and updates namespace_at" do
    src = <<-CR
      module Target
        module Sub
        end
      end
      alias AliasTarget = Target
      module Outer
        def Target.nested : Int32
          1
        end
      end
      def Target.top : String
        "ok"
      end
      def Target::Sub.scoped : Bool
        true
      end
      def ::Target.rooted : Int32
        2
      end
      def AliasTarget.aliased : Int32
        3
      end
      def Missing.fallback : Int32
        4
      end
      CR
    map = build({"a.cr" => src})
    file = FileId.new(0)
    target = map.lookup_path("Target").not_nil!
    sub = map.lookup_path("Target::Sub").not_nil!
    outer = map.lookup_path("Outer").not_nil!

    map[target].members["self.nested"]?.try(&.size).should eq 1
    map[target].members["self.top"]?.try(&.size).should eq 1
    map[target].members["self.rooted"]?.try(&.size).should eq 1
    map[target].members["self.aliased"]?.try(&.size).should eq 1
    map[sub].members["self.scoped"]?.try(&.size).should eq 1

    map[outer].members["self.nested"]?.should be_nil
    map[DefMap::PROGRAM].members["self.top"]?.should be_nil
    map[DefMap::PROGRAM].members["self.rooted"]?.should be_nil
    map[DefMap::PROGRAM].members["self.aliased"]?.should be_nil
    map[DefMap::PROGRAM].members["self.scoped"]?.should be_nil
    map[DefMap::PROGRAM].members["self.fallback"]?.try(&.size).should eq 1

    nested_site = map[target].members["self.nested"].first
    map.owner_of(nested_site).should eq target
    map.member_owner_of(nested_site).should eq target

    fallback_site = map[DefMap::PROGRAM].members["self.fallback"].first
    map.owner_of(fallback_site).should eq DefMap::PROGRAM
    map.member_owner_of(fallback_site).should be_nil

    # Receiver token stays in enclosing namespace; method name, signature, and body use Target.
    map.namespace_at(file, src.index!("Target.nested").to_u32).should eq outer
    map.namespace_at(file, src.index!("nested : Int32").to_u32).should eq target
    map.namespace_at(file, src.index!("Int32\n").to_u32).should eq target
    map.namespace_at(file, src.index!("1\n").to_u32).should eq target
    map.namespace_at(file, src.index!("Target.top").to_u32).should eq DefMap::PROGRAM
    map.namespace_at(file, src.index!("top : String").to_u32).should eq target
  end

  it "keeps subtypes, ancestors, and path lookups sound across incremental declarations and includes" do
    map = DefMap.new
    f0 = FileId.new(0_u32)
    f1 = FileId.new(1_u32)

    lower_item = ->(src : String) do
      Syntax::Parser.with_tree(src) { |t| Items::Lower.lower(t).items.first }
    end

    # Seed base types and materialize caches.
    map.declare_namespace(f0, lower_item.call("class Reference; end"))
    base = map.declare_namespace(f0, lower_item.call("class Base; end"))
    sub1 = map.declare_namespace(f0, lower_item.call("class Sub1 < Base; end"))
    map.subtypes(base).should eq [sub1]

    # New leaf subclass updates @subtypes_index incrementally.
    sub2 = map.declare_namespace(f1, lower_item.call("class Sub2 < Base; end"))
    map.subtypes(base).should eq [sub1, sub2]

    # Shadowing a previously resolved superclass invalidates ancestors & paths.
    map.declare_namespace(f0, lower_item.call("class Foo; end"))
    outer = map.declare_namespace(f0, lower_item.call("module Outer; end"))
    a = map.declare_namespace(f0, lower_item.call("class A < Foo; end"), outer)
    name_of(map, map.lookup_path("Foo", outer)).should eq "Foo"
    map.ancestors(a).map { |id| map[id].full_name }.should contain("Foo")

    outer_foo = map.declare_namespace(f1, lower_item.call("class Foo; end"), outer)
    name_of(map, map.lookup_path("Foo", outer)).should eq "Outer::Foo"
    map.ancestors(a).should contain(outer_foo)

    # Upgrading an implicit namespace adds implicit Reference superclass.
    ab = map.declare_namespace(f0, lower_item.call("class Imp::B; end"))
    imp = map[ab].namespace.not_nil!
    map.ancestors(imp).map { |id| map[id].full_name }.should eq ["Imp"]
    map.declare_namespace(f1, lower_item.call("class Imp; end"))
    map.ancestors(imp).map { |id| map[id].full_name }.should eq ["Imp", "Reference"]

    # Leaf add_include updates subtypes and invalidates cached qualified lookups.
    mod_item = lower_item.call("module Mix\n  class Nested; end\nend")
    mix = map.declare_namespace(f0, mod_item)
    map.declare_namespace(f0, mod_item.children.first, mix)
    leaf = map.declare_namespace(f0, lower_item.call("class Leaf; end"))
    map.lookup_path("Leaf::Nested").should be_nil
    map.subtypes(mix).should be_empty
    map.add_include(leaf, "Mix", Site.new(f1, lower_item.call("class Leaf; end")))
    name_of(map, map.lookup_path("Leaf::Nested")).should eq "Mix::Nested"
    map.subtypes(mix).should eq [leaf]
  end

  it "isolates top-level file-private types per file and matches Crystal lookup precedence" do
    map = build({
      "a.cr" => <<-CR,
        class Reference; end
        class Shared
          def pub_m; end
        end
        private class Example
          def only_a; end
          class Nested; end
        end
        private class Example
          def also_a; end
        end
        class Example::Extra; end
        def Example.from_a; end
        private class Shared
          def priv_a; end
        end
        private module MixA
          def mix_a; end
        end
        private struct PointA
          def x; end
        end
        private enum ModeA
          Fast
        end
        private lib LibPrivA
          fun ping : Int32
        end
        private alias AliasA = Example
        class UserA < Example
          include MixA
        end
        module ScopeA
          class Inner; end
        end
        CR
      "b.cr" => <<-CR,
        private class Example
          def only_b; end
        end
        class Example
          def public_example; end
        end
        CR
    })
    f0 = FileId.new(0_u32)
    f1 = FileId.new(1_u32)

    # Distinct TypeIds for file-private Example in a.cr, file-private Example in b.cr, and public Example.
    ex_a = map.lookup_path("Example", file: f0).not_nil!
    ex_b = map.lookup_path("Example", file: f1).not_nil!
    ex_pub = map.lookup_path("::Example", file: f0).not_nil!
    ex_no_file = map.lookup_path("Example").not_nil!

    ex_a.should_not eq ex_b
    ex_a.should_not eq ex_pub
    ex_b.should_not eq ex_pub
    ex_no_file.should eq ex_pub

    map[ex_a].private_type?.should be_true
    map[ex_a].private_file.should eq f0
    map[ex_b].private_type?.should be_true
    map[ex_b].private_file.should eq f1
    map[ex_pub].private_type?.should be_false
    map[ex_pub].private_file.should be_nil

    # Reopening and explicit-receiver defs attach to the file's own private type.
    map[ex_a].members.keys.sort.should eq ["also_a", "only_a", "self.from_a"]
    map[ex_b].members.keys.sort.should eq ["only_b"]
    map[ex_pub].members.keys.sort.should eq ["public_example"]

    # Nested types inside a file-private type belong to that file's private owner.
    nested_a = map.lookup_path("Example::Nested", file: f0).not_nil!
    extra_a = map.lookup_path("Example::Extra", file: f0).not_nil!
    map[nested_a].namespace.should eq ex_a
    map[nested_a].private_type?.should be_false
    map.file_private_owner(nested_a).should eq f0
    map[extra_a].namespace.should eq ex_a
    map.lookup_path("Example::Nested", file: f1).should be_nil
    map.lookup_path("::Example::Nested", file: f0).should be_nil

    # File-private Shared shadows public Shared in a.cr (including from inside ScopeA),
    # while ::Shared and b.cr resolve public Shared.
    scope_a = map.lookup_path("ScopeA", file: f0).not_nil!
    shared_a = map.lookup_path("Shared", scope_a, file: f0).not_nil!
    shared_pub = map.lookup_path("::Shared", scope_a, file: f0).not_nil!
    shared_a.should_not eq shared_pub
    map.lookup_path("Shared", file: f1).should eq shared_pub

    # Superclass, include, and alias resolve file-private types in their declaring file.
    user_a = map.lookup_path("UserA", file: f0).not_nil!
    mix_a = map.lookup_path("MixA", file: f0).not_nil!
    map.superclass(user_a).should eq ex_a
    map.includes(user_a).should eq [mix_a]
    map.lookup_path("AliasA", file: f0).should eq ex_a
    map.lookup_path("AliasA", file: f1).should be_nil
    %w(PointA ModeA LibPrivA).each do |name|
      id = map.lookup_path(name, file: f0).not_nil!
      map[id].private_type?.should be_true
      map[id].private_file.should eq f0
      map.lookup_path(name, file: f1).should be_nil
      map.lookup_path("::#{name}", file: f0).should be_nil
    end
  end

  it "enforces namespace-private visibility and file-private constant scoping" do
    map = build({
      "a.cr" => <<-CR,
        module Outer
          private class Secret; end
          private struct SecretBox; end
          private enum SecretMode
            One
          end
          private alias SecretAlias = Secret
          private LIMIT = 10
          class Public; end
        end
        class Sub
          include Outer
        end
        private TOP = 1
        class TOP; end
        CR
      "b.cr" => <<-CR,
        private TOP = 2
        PUB = 3
        CR
    })
    f0 = FileId.new(0_u32)
    f1 = FileId.new(1_u32)
    outer = map.lookup_path("Outer").not_nil!
    sub = map.lookup_path("Sub").not_nil!

    # Namespace-private types are visible unqualified in Outer and includers, hidden via Outer::.
    secret = map.lookup_path("Secret", outer).not_nil!
    map[secret].private_type?.should be_true
    map[secret].private_file.should be_nil
    map.lookup_path("Secret", sub).should eq secret
    map.lookup_path("Outer::Secret", outer).should be_nil
    map.lookup_path("Outer::Secret").should be_nil
    map.lookup_path("::Outer::Secret", include_private: true).should eq secret
    %w(SecretBox SecretMode SecretAlias).each do |name|
      id = map.lookup_path_raw(name, outer).not_nil!
      map[id].private_type?.should be_true
      map[id].private_file.should be_nil
      map.lookup_path_raw(name, sub).should eq id
      map.lookup_path_raw("Outer::#{name}", outer).should be_nil
      map.lookup_path_raw("Outer::#{name}").should be_nil
    end

    # Namespace-private constant follows the same unqualified vs qualified rule.
    map.lookup_constant_site(outer, "LIMIT", include_private: true).should_not be_nil
    map.lookup_constant_site(sub, "LIMIT", include_private: true).should_not be_nil
    map.lookup_constant_site(outer, "LIMIT", include_private: false).should be_nil

    # Top-level file-private constants stay per-file and shadow public top-level types.
    map.lookup_constant_site(DefMap::PROGRAM, "TOP", file: f0).not_nil![1].file.should eq f0
    map.lookup_constant_site(DefMap::PROGRAM, "TOP", file: f1).not_nil![1].file.should eq f1
    map.lookup_constant_site(DefMap::PROGRAM, "TOP", file: nil).should be_nil
    map.shadowing_constant_owner("TOP", DefMap::PROGRAM, file: f0).should eq DefMap::PROGRAM
    map.shadowing_constant_owner("TOP", DefMap::PROGRAM, file: nil).should be_nil
    map.lookup_constant_site(DefMap::PROGRAM, "PUB", file: f0).not_nil![1].file.should eq f1
  end

  # Regression coverage for #92.
  it "evaluates protected access across hierarchies, namespaces, aliases, top-level, and file-private types" do
    map = build({
      "a.cr" => <<-CR,
        class Object; end
        class Reference < Object; end

        module TopMix; end
        include TopMix

        class External; end

        module App
          module Sub1
            class Deep; end
          end
          module Sub2
            class Other; end
          end
          class Base < External; end
          class Peer; end
          alias PeerAlias = Peer
        end

        class SubOfAppBase < App::Base; end
        class Unrelated; end
        class Box(T); end

        module ExtOnly; end
        class ExtHost
          extend ExtOnly
        end

        module SharedMod; end
        class ModA
          include SharedMod
        end
        class ModB
          include SharedMod
        end

        private class PrivA
          class Nested; end
        end
        private class PrivB; end
        CR
      "b.cr" => <<-CR,
        private class PrivOther; end
        CR
    })
    f0 = FileId.new(0_u32)
    f1 = FileId.new(1_u32)

    obj = map.lookup_path("Object").not_nil!
    top_mix = map.lookup_path("TopMix").not_nil!
    ext = map.lookup_path("External").not_nil!
    app = map.lookup_path("App").not_nil!
    deep = map.lookup_path("App::Sub1::Deep").not_nil!
    other = map.lookup_path("App::Sub2::Other").not_nil!
    base = map.lookup_path("App::Base").not_nil!
    peer = map.lookup_path("App::Peer").not_nil!
    peer_alias = map.lookup_path_raw("App::PeerAlias").not_nil!
    sub_app = map.lookup_path("SubOfAppBase").not_nil!
    unrelated = map.lookup_path("Unrelated").not_nil!
    box = map.lookup_path("Box").not_nil!
    ext_only = map.lookup_path("ExtOnly").not_nil!
    ext_host = map.lookup_path("ExtHost").not_nil!
    shared_mod = map.lookup_path("SharedMod").not_nil!
    mod_a = map.lookup_path("ModA").not_nil!
    mod_b = map.lookup_path("ModB").not_nil!
    priv_a = map.lookup_path("PrivA", file: f0).not_nil!
    priv_a_nested = map.lookup_path("PrivA::Nested", file: f0).not_nil!
    priv_b = map.lookup_path("PrivB", file: f0).not_nil!
    priv_other = map.lookup_path("PrivOther", file: f1).not_nil!

    # Same type, alias, and nested same top-level namespace.
    map.has_protected_access_to?(box, box).should be_true
    map.has_protected_access_to?(peer, base).should be_true
    map.has_protected_access_to?(peer_alias, base).should be_true
    map.has_protected_access_to?(deep, other).should be_true
    map.has_protected_access_to?(app, deep).should be_true
    map.has_protected_access_to?(deep, app).should be_true

    # Hierarchy (both directions) and module includers.
    map.has_protected_access_to?(sub_app, base).should be_true
    map.has_protected_access_to?(base, sub_app).should be_true
    map.has_protected_access_to?(mod_a, shared_mod).should be_true
    map.has_protected_access_to?(shared_mod, mod_a).should be_true
    map.has_protected_access_to?(mod_b, shared_mod).should be_true
    map.has_protected_access_to?(mod_a, mod_b).should be_false

    # One-sided parent namespace rule: SubOfAppBase's parent is in App, but App::Peer does not reach External.
    map.has_protected_access_to?(sub_app, peer).should be_true
    map.has_protected_access_to?(peer, ext).should be_false

    # Extended module is not in instance ancestors.
    map.has_protected_access_to?(ext_host, ext_only).should be_false

    # Unrelated top-level types and PROGRAM boundaries.
    map.has_protected_access_to?(unrelated, peer).should be_false
    map.has_protected_access_to?(unrelated, ext).should be_false
    map.has_protected_access_to?(DefMap::PROGRAM, DefMap::PROGRAM).should be_true
    map.has_protected_access_to?(DefMap::PROGRAM, top_mix).should be_true
    map.has_protected_access_to?(DefMap::PROGRAM, peer).should be_false
    map.has_protected_access_to?(DefMap::PROGRAM, obj).should be_false
    map.has_protected_access_to?(unrelated, DefMap::PROGRAM).should be_false
    map.has_protected_access_to?(unrelated, top_mix).should be_false
    map.has_protected_access_to?(unrelated, obj).should be_true

    # Top-level file-private types share their FileModule namespace within one file only.
    map.has_protected_access_to?(priv_b, priv_a).should be_true
    map.has_protected_access_to?(priv_b, priv_a_nested).should be_true
    map.has_protected_access_to?(priv_a, priv_other).should be_false
    map.has_protected_access_to?(unrelated, priv_a).should be_false
    map.has_protected_access_to?(priv_a, unrelated).should be_false
  end
end
