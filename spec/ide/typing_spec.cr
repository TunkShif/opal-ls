require "../spec_helper"

describe Opal::IDE::Typing do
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
    typing.on_def_body_expansion = ->(site : Opal::Semantics::Site, res : Opal::Macros::Result) : Nil do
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
