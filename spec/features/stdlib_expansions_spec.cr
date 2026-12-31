require "../support/feature_client"
require "../support/prelude"

describe "native stdlib expansions" do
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
    # Uses real_stdlib to verify full-view primitives.cr expansion (#102).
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

  it "supports completion, hover, definition, and case snippets on macro-generated enums without compiler facts" do
    app = {
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        enum DynCode
          {% for name in %w(Pending InFlight) %}
            {{ name.id }}
          {% end %}
        end

        @[Flags]
        enum DynPerm : UInt8
          {% for name in %w(Read Write) %}
            {{ name.id }}
          {% end %}
        end

        def case_demo(code : DynCode)
          case code
          in
          end
        end

        def demo(code : DynCode, perm : DynPerm)
          a = code.in_flight?
          b = DynPerm::None
          c = DynPerm::All
          d = perm.none?
          e = perm.read?
          code.
          DynPerm::
          perm.
          {a, b, c, d, e}
        end
        CR
    }
    snippets = {completion: {completionItem: {snippetSupport: true}}}
    c = FeatureClient.new(app, PRELUDE_FILES, text_document_caps: snippets)
    begin
      c.open("src/app.cr")
      c.hover!("src/app.cr", "a = ").should contain "a : Bool\n"
      c.hover!("src/app.cr", "b = ").should contain "b : DynPerm\n"
      c.hover!("src/app.cr", "c = ").should contain "c : DynPerm\n"
      c.hover!("src/app.cr", "d = ").should contain "d : Bool\n"
      c.hover!("src/app.cr", "e = ").should contain "e : Bool\n"

      c.hover!("src/app.cr", "in_flight?").should contain "DynCode#in_flight?() : Bool"
      c.hover!("src/app.cr", "DynPerm::None", 9).should contain "DynPerm::None : DynPerm"
      c.hover!("src/app.cr", "DynPerm::All", 9).should contain "DynPerm::All : DynPerm"

      none_defs = c.locations("textDocument/definition", "src/app.cr", "DynPerm::None", 9)
      none_defs.should_not be_empty
      none_defs.first.line.should eq 8

      pred_defs = c.locations("textDocument/definition", "src/app.cr", "in_flight?")
      pred_defs.should_not be_empty
      pred_defs.first.line.should eq 2

      code_items = c.completion_items("src/app.cr", c.pos("src/app.cr", "code.\n", 5))
      code_items.map(&.["label"].as_s).should contain("pending?")
      code_items.map(&.["label"].as_s).should contain("in_flight?")

      perm_consts = c.completion_items("src/app.cr", c.pos("src/app.cr", "DynPerm::\n", 9))
      %w(Read Write None All).each { |k| perm_consts.map(&.["label"].as_s).should contain(k) }

      perm_items = c.completion_items("src/app.cr", c.pos("src/app.cr", "perm.\n", 5))
      %w(read? write? none?).each { |k| perm_items.map(&.["label"].as_s).should contain(k) }
      perm_items.map(&.["label"].as_s).should_not contain("all?")

      # Exhaustive `case` branch snippets see macro-generated enum members.
      case_items = c.completion_items("src/app.cr", c.pos("src/app.cr", "  in\n", 4))
      branch = case_items.find { |i| i["textEdit"]?.try(&.["newText"]?.try(&.as_s.includes?(".in_flight?"))) }
      branch.should_not be_nil
      branch.not_nil!["textEdit"]["newText"].as_s.should contain ".pending?"
    ensure
      c.cleanup
    end
  end

  it "registers real stdlib Errno members and predicates natively without compiler facts", tags: "slow" do
    app = {
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        def check(err : Errno)
          v = Errno::ENOENT
          a = err.enoent?
          b = err.e2_big?
          c = err.none?
          Errno::
          err.
          {v, a, b, c}
        end
        CR
    }
    # Uses real_stdlib to verify stdlib errno.cr inline macro expansion (#103).
    c = FeatureClient.new(app, real_stdlib: true)
    begin
      c.open("src/app.cr")
      c.hover!("src/app.cr", "v = ").should contain "v : Errno\n"
      c.hover!("src/app.cr", "a = ").should contain "a : Bool\n"
      c.hover!("src/app.cr", "b = ").should contain "b : Bool\n"
      c.hover!("src/app.cr", "c = ").should contain "c : Bool\n"

      enoent_hover = c.hover!("src/app.cr", "enoent?")
      enoent_hover.should contain "Errno#enoent?() : Bool"
      enoent_hover.should contain "equals `ENOENT`"

      defs = c.locations("textDocument/definition", "src/app.cr", "enoent?")
      defs.should_not be_empty
      defs.first.uri.should end_with("errno.cr")

      consts = c.completion_items("src/app.cr", c.pos("src/app.cr", "Errno::\n", 7))
      %w(NONE ENOENT EPERM E2BIG).each { |k| consts.map(&.["label"].as_s).should contain(k) }

      methods = c.completion_items("src/app.cr", c.pos("src/app.cr", "err.\n", 4))
      %w(none? enoent? eperm? e2_big?).each { |k| methods.map(&.["label"].as_s).should contain(k) }
    ensure
      c.cleanup
    end
  end
end
