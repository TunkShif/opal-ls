require "../spec_helper"
require "../../tools/probes/support/declaration_prefix"

include Opal

private def add_prefix_source(map, text, file = 1_u32)
  Syntax::Parser.with_tree(text) do |tree|
    map.add_file(FileId.new(file), Items::Lower.lower(tree))
  end
end

describe DeclarationPrefix::Layout do
  it "counts each pre-existing owner, directory and overload list at most once" do
    map = Semantics::DefMap.new
    add_prefix_source(map, "class Widget; def paint(x); end; end")
    layout = DeclarationPrefix::Layout.new(map)
    layout.projection(map)[:detached_bytes].should eq 0
    add_prefix_source(map, "class Widget; def extra; end; end")
    added = layout.projection(map)
    added[:copied_owners].should eq 1
    added[:copied_families].should eq 0
    add_prefix_source(map, "class Widget; def paint; end; end")
    first = layout.projection(map)
    first[:copied_families].should eq 1
    (first[:detached_bytes] - added[:detached_bytes]).should eq DeclarationPrefix.array_bytes(1, sizeof(Semantics::Site))
    add_prefix_source(map, "class Widget; def paint(x, y); end; end")
    layout.projection(map).should eq first
  end

  it "excludes shared file items and payload text from the byte model" do
    sizes = ["1", "1" * 1024].map do |text|
      map = Semantics::DefMap.new
      add_prefix_source(map, "class Widget; VALUE = \"#{text}\"; end")
      DeclarationPrefix::Layout.new(map).projection(map)
    end
    sizes.first.should eq sizes.last
    sizes.first[:generated_items].should eq 0
  end
end

describe DeclarationPrefix::Values do
  it "counts distinct nested values and tree owners without following cycles" do
    Syntax::Parser.with_tree("x") do |tree|
      node = Macros::NodeV.new(tree.root, "Call")
      list = Macros::ArrV.new([node.as(Macros::Value), node], name: Macros::NodeV.new(tree.root, "Call"))
      list.elems << list
      values = DeclarationPrefix::Values.new
      values.visit(list)
      values.counts.should eq({"container" => 1, "cycle" => 1, "native_node" => 2})
      values.trees.should eq Set{tree.object_id}
    end
  end
end

describe "program-specific finished hooks" do
  it "keeps the original reader and the sibling's generated method independent in either order" do
    source = <<-CR
      class Probe
        macro finished
          def chosen
            {{ @type.has_method?(:only_here) }}
          end
        end
      end
      CR
    inputs = [source, "class Probe; def only_here; 1; end; end", "class Other; end"]
    trees = inputs.map { |s| Syntax::Parser.with_tree(s) { |tree| Items::Lower.lower(tree) } }
    cache = Semantics::ExpansionCache.new
    build = ->(suffix : Int32, shared : Bool) do
      builder = Semantics::DefMapBuilder.new(
        flags: Set(String).new,
        file_tree: ->(id : FileId) { trees[id.value]? },
        file_text: ->(id : FileId) { inputs[id.value]? },
        file_path: ->(id : FileId) { "#{id.value}.cr".as(String?) },
        resolve_require: ->(_name : String, _from : String) { [] of FileId },
        cache: shared ? cache : nil,
      )
      builder.build([FileId.new(0_u32), FileId.new(suffix.to_u32)])
    end
    [1, 2].each do |first|
      cache.clear
      held = build.call(first, true)
      before = DeclarationPrefix.digest(held)
      [3 - first, first].each do |suffix|
        sibling = build.call(suffix, true)
        generated = sibling.expansions.expansions.find! { |e| e.macro_name == "finished" }
        generated.text.should contain(suffix == 1 ? "true" : "false")
        DeclarationPrefix.digest(sibling).should eq DeclarationPrefix.digest(build.call(suffix, false))
        DeclarationPrefix.digest(held).should eq before
      end
    end
  end
end
