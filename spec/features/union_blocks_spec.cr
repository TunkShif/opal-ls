require "../support/feature_client"
require "../support/prelude"

# A block on a union receiver joins the block arg types of every member it
# can dispatch to (issue #5).
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class Object
      def tap(&)
        yield self
        self
      end
    end

    class A
      def each(& : Int32 ->) : Nil
      end

      def each_pair(&)
        yield 1, "a"
      end

      def map_one(&)
        yield 1
      end

      def with_ctx(&)
        with self yield
      end

      def label : Int32
        1
      end
    end

    class B
      def each(& : String ->) : Nil
      end

      def each_pair(&)
        yield 2.0, :b
      end

      def map_one(&)
        yield "x"
      end

      def with_ctx(&)
        with self yield
      end

      def label : String
        "b"
      end
    end

    def coin : Bool
      1 == 1
    end

    def pick_ab : A | B
      coin ? A.new : B.new
    end

    def pick_h : Hash(String, Int32) | Hash(String, Bool)
      coin ? {"a" => 1} : {"a" => true}
    end

    def pick_h2 : Hash(String, Bool) | Hash(String, Int32)
      coin ? {"a" => true} : {"a" => 1}
    end

    def pick_opt : Int32?
      coin ? 1 : nil
    end

    pick_ab.each { |x| x }
    pick_ab.each_pair { |p1, p2| {p1, p2} }
    mapped_short = pick_ab.map_one(&.to_s)
    pick_ab.with_ctx { ctx_lbl = label }
    pick_opt.tap { |t_val| tapped_val = t_val }
    pick_h.each { |k, v| v }
    pick_h2.each { |k2, v2| v2 }
    pick_h.each { |kv| kv }
    {"a" => 1}.each { |k3, v3| v3 }
    CR
}

describe "blocks on union receivers" do
  it "joins the block arg types of every dispatch target" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      x = c.hover!("src/app.cr", "x }")
      x.should contain "Int32"
      x.should contain "String"
      # Custom yield-based methods without `& :` restrictions join every yielded arg.
      p1 = c.hover!("src/app.cr", "p1, p2")
      p1.should contain "Int32"
      p1.should contain "Float64"
      p2 = c.hover!("src/app.cr", "p2|")
      p2.should contain "String"
      p2.should contain "Symbol"
      # Shorthand `&.to_s` blocks and `with self yield` join across targets.
      c.hover!("src/app.cr", "mapped_short = ").should contain "mapped_short : String\n"
      ctx_lbl = c.hover!("src/app.cr", "ctx_lbl = ")
      ctx_lbl.should contain "Int32"
      ctx_lbl.should contain "String"
      # Nilable union receiver with Object#tap.
      c.hover!("src/app.cr", "tapped_val = ").should contain "tapped_val : Int32?\n"
      c.hover!("src/app.cr", "k, ").should contain "k : String\n"
      v = c.hover!("src/app.cr", "v }")
      v.should contain "Int32"
      v.should contain "Bool"
      # Member order in the union does not change the joined type.
      v2 = c.hover!("src/app.cr", "v2 }")
      v2.should eq v.gsub("v :", "v2 :")
      # Same-size tuples merge element by element before the join, so one
      # block arg gets the merged tuple.
      c.hover!("src/app.cr", "kv }").should contain "kv : Tuple(String, Bool | Int32)\n"
      # Non-union control: a plain Hash#each.
      c.hover!("src/app.cr", "v3 }").should contain "v3 : Int32\n"
    end
  end
end
