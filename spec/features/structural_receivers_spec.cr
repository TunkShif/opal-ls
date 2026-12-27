require "../support/feature_client"

private SRC = <<-CR
  require "json"
  nt = {error: "x", code: 1}
  nt.to_json
  t = {1, ""}
  t.to_json
  pr = ->(x : Int32) { x }
  pr.to_s
  p2 = ->(x : Int32, y : String) { true }
  c = t.size
  n = nt.size
  a = nt.keys
  v = nt.values
  f = t.first
  l = t.last
  d = t[0]
  e = nt[:error]
  pc = pr.call(1)
  ar = pr.arity
  b = p2[1, "x"]
  m = t.map { |x| x }
  x = rand > 0.5 ? {1} : nil
  if x.responds_to?(:size)
    y = x
  end
  # Additional structural receiver matrix coverage (#22, #75; Refs #93).
  idx = 0
  t_new = Tuple.new("a", 1)
  t_neg = t[-1]
  t_dyn = t[idx]
  t_opt = t[0]?
  t_oob = t[9]?
  t_arr = t.to_a
  t_sel = t.select { |el| el.is_a?(Int32) }
  t_fnd = t.find { |el| el.is_a?(String) }
  t_inc = t.includes?(1)
  t.each { |te| t_each_el = te }
  nt_new = NamedTuple.new(a: 1, b: "x")
  nt_str = nt["error"]
  nt_opt = nt[:error]?
  nt_miss = nt[:missing]?
  nt_arr = nt.to_a
  nt_hash = nt.to_h
  nt_fch = nt.fetch(:error, "fb")
  nt.each { |nk, nv| nt_pair = {nk, nv} }
  p0 = -> { 42 }
  p0_val = p0.call
  pnil = ->(z : Int32) : Nil { nil }
  pnil_val = pnil.call(1)
  pr_ptr = pr.pointer
  pr_cls = pr.closure?
  CR

describe "structural receivers (Tuple / NamedTuple / Proc)", tags: "slow" do
  it "resolves stdlib methods on tuple, named tuple and proc receivers" do
    c = FeatureClient.new({"src/main.cr" => SRC}, real_stdlib: true)
    begin
      c.open("src/main.cr")

      c.hover!("src/main.cr", "nt.to_json", 3).should contain "def Object#to_json() : String"
      c.hover!("src/main.cr", "}\nt.to_json", 5).should contain "def Object#to_json() : String"
      c.locations("textDocument/definition", "src/main.cr", "nt.to_json", 3).first.uri.should end_with "json/to_json.cr"
      c.locations("textDocument/definition", "src/main.cr", "}\nt.to_json", 5).first.uri.should end_with "json/to_json.cr"

      c.hover!("src/main.cr", "pr.to_s", 3).should_not be_nil

      {
        {"c = ", "Int32"},
        {"n = ", "Int32"},
        {"a = ", "Tuple(Symbol, Symbol)"},
        {"v = ", "Tuple(String, Int32)"},
        {"f = ", "Int32"},
        {"l = ", "String"},
        {"d = ", "Int32"},
        {"e = ", "String"},
        {"pc = ", "Int32"},
        {"ar = ", "Int32"},
        {"b = ", "Bool"},
        {"t_new = ", "Tuple(String, Int32)"},
        {"t_neg = ", "String"},
        {"t_dyn = ", "String | Int32"},
        {"t_opt = ", "Int32"},
        {"t_oob = ", "Nil"},
        {"t_arr = ", "Array(String | Int32)"},
        {"t_sel = ", "Array(String | Int32)"},
        {"t_fnd = ", "String | Int32 | Nil"},
        {"t_inc = ", "Bool"},
        {"t_each_el = ", "String | Int32"},
        {"nt_new = ", "NamedTuple(a: Int32, b: String)"},
        {"nt_str = ", "String"},
        {"nt_opt = ", "String"},
        {"nt_miss = ", "Nil"},
        {"nt_arr = ", "Array(Tuple(Symbol, String | Int32))"},
        {"nt_hash = ", "Hash(Symbol, String | Int32)"},
        {"nt_fch = ", "String | Int32"},
        {"p0_val = ", "Int32"},
        {"pnil_val = ", "Nil"},
        {"pr_ptr = ", "Pointer(Void)"},
        {"pr_cls = ", "Bool"},
      }.each do |(needle, type)|
        c.hover!("src/main.cr", needle).should contain "#{needle.rchop(" = ")} : #{type}\n"
      end

      nt_pair = c.hover!("src/main.cr", "nt_pair = ")
      nt_pair.should contain "Symbol"
      nt_pair.should contain "String"
      nt_pair.should contain "Int32"

      c.hover!("src/main.cr", "m = ").should_not contain "m : Array(Int32)\n"
      c.hover!("src/main.cr", "y = ").should contain "y : Tuple(Int32)\n"
    ensure
      c.try(&.cleanup)
    end
  end

  it "completes named tuple members from ::NamedTuple and proc members from ::Proc", tags: "slow" do
    c = FeatureClient.new({"src/main.cr" => SRC}, real_stdlib: true)
    begin
      labels = c.completion_items("src/main.cr", c.pos("src/main.cr", "nt.to_json", 3)).map(&.["label"].as_s)
      labels.should contain "keys"
      labels.should_not contain "first"

      labels = c.completion_items("src/main.cr", c.pos("src/main.cr", "}\nt.to_json", 4)).map(&.["label"].as_s)
      labels.should contain "first"

      labels = c.completion_items("src/main.cr", c.pos("src/main.cr", "pr.to_s", 3)).map(&.["label"].as_s)
      labels.should contain "arity"
      labels.should contain "pointer"
      labels.should contain "closure?"
    ensure
      c.try(&.cleanup)
    end
  end
end
