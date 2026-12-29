require "../support/feature_client"
require "../support/prelude"

# Stdlib compiler facts applied to the index: methods that stdlib macros
# generate, located at the generating `{% for %}`.
private GENERATED = <<-CR
  struct Int32
    {% for t in [Int32, Int64, Float32, Float64] %}
      def -(other : {{t}}) : {{t}}
      end
    {% end %}
  end
  struct Enum
    {% for t in [UInt8] %}
      def to_{{t.stringify.downcase.id}} : {{t}}
      end
    {% end %}
  end
  CR

private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    enum Color
      Red
    end

    def run(x)
      a = 1 - x
      n = 0
      n -= x
      b = 1 - 2.0
      c = Color::Red.to_u8
      d = Color::Red.red?
      1.
    end
    CR
}

private def with_facts(&)
  with_client(APP, PRELUDE_FILES.merge({"generated.cr" => GENERATED})) do |c|
    file = File.join(c.root, ".stdlib", "generated.cr")
    fact = ->(owner : String, line : Int32, header : String) do
      Opal::Compiler::Exporter::MethodFact.new(owner, false, "public", file, line, 3, header)
    end
    c.server.index.stdlib_facts = Opal::Workspace::CompilerFacts.new([
      # As the compiler prints `primitives.cr`'s operators.
      fact.call("Int32", 2, "-(other : Int32) : self"),
      fact.call("Int32", 2, "-(other : Int64) : self"),
      fact.call("Int32", 2, "-(other : Float32) : Float32"),
      fact.call("Int32", 2, "-(other : Float64) : Float64"),
      fact.call("Enum", 8, "to_u8() : UInt8"),
    ])
    yield c, c.open("src/app.cr")
  end
end

private def hover_text(c, u, needle, shift = 0) : String
  c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", needle, shift)})["contents"]["value"].as_s
end

describe "stdlib compiler facts" do
  it "types macro-generated stdlib methods, with the built-in rules first" do
    with_facts do |c, u|
      # `x` is unknown: both `-` overloads fit, but the number rule says
      # Int32 (not Int32 | Float32 | Float64), in `n -= x` too.
      hover_text(c, u, "a = ").should contain "a : Int32\n"
      hover_text(c, u, "n -= ").should contain "n : Int32\n"
      hover_text(c, u, "b = ").should contain "b : Float64\n"
      hover_text(c, u, "c = ").should contain "c : UInt8\n"
      # Facts of the project's enum aren't there (no check ran): the
      # predicate rule still types it.
      hover_text(c, u, "d = ").should contain "d : Bool\n"
      hover_text(c, u, "to_u8", 1).should contain "Enum#to_u8() : UInt8"
    end
  end

  it "lists the generated overloads in completion" do
    with_facts do |c, u|
      items = c.completion_items("src/app.cr", c.pos("src/app.cr", "1.\n", 2))
      minus = items.find! { |i| i["label"] == "-" }
      minus["detail"].as_s.should contain "(+3 overloads)"
    end
  end

  it "expands real stdlib primitives.cr numeric overloads natively without compiler facts", tags: "slow" do
    app = {
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        def demo(n : Int32)
          a = n + 2
          b = n + 2.5
          ch = 65.unsafe_chr
          i64 = n.to_i64
          u8 = n.to_u8!
          n.
          {a, b, ch, i64, u8}
        end
        CR
    }
    # Uses real_stdlib to verify full-view primitives.cr expansion with compiler.facts disabled (#102).
    c = FeatureClient.new(app, real_stdlib: true)
    begin
      c.open("src/app.cr")
      map = c.server.index.def_map
      int32 = map.lookup_path("Int32").not_nil!
      map[int32].members["+"]?.not_nil!.size.should eq 12

      c.hover!("src/app.cr", "a = ").should contain "a : Int32\n"
      c.hover!("src/app.cr", "b = ").should contain "b : Float64\n"
      c.hover!("src/app.cr", "ch = ").should contain "ch : Char\n"
      c.hover!("src/app.cr", "i64 = ").should contain "i64 : Int64\n"
      c.hover!("src/app.cr", "u8 = ").should contain "u8 : UInt8\n"

      plus_hover = c.hover!("src/app.cr", "+ 2")
      plus_hover.should contain "Int32#+"
      plus_hover.should_not contain "compiler-defined"

      defs = c.locations("textDocument/definition", "src/app.cr", "+ 2")
      defs.should_not be_empty
      defs.first.uri.should end_with("primitives.cr")

      items = c.completion_items("src/app.cr", c.pos("src/app.cr", "n.\n", 2))
      plus = items.find! { |i| i["label"] == "+" }
      plus["detail"].as_s.should contain "(+12 overloads)"
      items.any? { |i| i["label"] == "unsafe_chr" }.should be_true
    ensure
      c.cleanup
    end
  end
end
