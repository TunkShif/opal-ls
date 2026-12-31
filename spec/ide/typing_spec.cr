require "../spec_helper"

describe Opal::IDE::Typing do
  it "fires on_fact_body_used for synthetic and attached compiler fact bodies" do
    src = <<-CR
      class Box
        getter val

        def demo
          a = val
          b = extra
          {a, b}
        end
      end
      CR
    vfs = Opal::VFS.new
    uri = Opal::VFS.uri_for("/box.cr")
    state = vfs.open(uri, src, 1_i64)
    tree = Opal::Items::Lower.lower(state.tree)
    map = Opal::Semantics::DefMap.new
    map.add_file(state.id, tree)

    facts = Opal::Workspace::CompilerFacts.new(
      [
        Opal::Compiler::Exporter::MethodFact.new("Box", false, "public", "/box.cr", 2, 3, "val()", body: "1"),
        Opal::Compiler::Exporter::MethodFact.new("Box", false, "public", "/box.cr", 1, 1, "extra()", body: "\"hi\""),
      ],
      [] of Opal::Compiler::Exporter::IvarFact,
    )
    facts.apply(map, ->(_p : String) { state.id }, ->(_p : String) { src.as(String?) }, Set{state.id})

    typing = Opal::IDE::Typing.new(map, vfs)
    events = [] of {String, Symbol}
    typing.on_fact_body_used = ->(site : Opal::Semantics::Site, kind : Symbol) do
      events << {site.item.name, kind}
    end

    bodies = Opal::IDE::Bodies.new(state)
    pos = src.byte_index("a = val").not_nil!.to_u32
    typing.infer_at(state, bodies, pos).should_not be_nil

    events.should contain({"val", :attached_body})
    events.should contain({"extra", :synthetic_body})
  end

  it "fires on_def_body_expansion with success and failure results" do
    src = <<-CR
      class Foo
        def ok_macro
          {% begin %}
            42
          {% end %}
        end

        def bad_macro
          {% begin %}
            {{ run("echo", "nope") }}
          {% end %}
        end

        def run_both
          a = ok_macro
          b = bad_macro
          {a, b}
        end
      end
      CR
    vfs = Opal::VFS.new
    uri = Opal::VFS.uri_for("/foo.cr")
    state = vfs.open(uri, src, 1_i64)
    tree = Opal::Items::Lower.lower(state.tree)
    map = Opal::Semantics::DefMap.new
    map.add_file(state.id, tree)

    typing = Opal::IDE::Typing.new(map, vfs)
    seen = {} of String => Opal::Macros::Result
    typing.on_def_body_expansion = ->(site : Opal::Semantics::Site, res : Opal::Macros::Result) do
      seen[site.item.name] = res
    end

    bodies = Opal::IDE::Bodies.new(state)
    pos = src.byte_index("a = ok_macro").not_nil!.to_u32
    typing.infer_at(state, bodies, pos).should_not be_nil

    seen["ok_macro"]?.try(&.text).should_not be_nil
    seen["bad_macro"]?.try(&.text).should be_nil
    seen["bad_macro"]?.try(&.failure).should_not be_nil
  end
end

describe Opal::IDE::Typing do
  it "keeps call facts distinct when a method occupies the entire file" do
    vfs = Opal::VFS.new
    state = vfs.open(Opal::VFS.uri_for("/only.cr"), "def example; inner_call; end", 1_i64)
    map = Opal::Semantics::DefMap.new
    map.add_file(state.id, Opal::Items::Lower.lower(state.tree))
    typing = Opal::IDE::Typing.new(map, vfs)
    bodies = Opal::IDE::Bodies.new(state)
    method = bodies.of_def(state.tree.root.named_children.first)
    method.range.should eq bodies.file_body.range
    typing.body_call_facts(state, bodies.file_body).should be_empty
    typing.body_call_facts(state, method).has_key?("inner_call").should be_true
  end
end
