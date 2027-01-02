require "../spec_helper"
require "file_utils"

include Opal

private def with_diag_project(
  files : Hash(String, String),
  stdlib : Hash(String, String)? = nil,
  target : String = "x86_64-unknown-linux-gnu",
  empty_dirs : Array(String) = [] of String,
  &
)
  root = File.tempname("opal-diag")
  Dir.mkdir_p(root)
  files.each do |rel, text|
    full = File.join(root, rel)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  empty_dirs.each { |rel| Dir.mkdir_p(File.join(root, rel)) }

  std_dir = nil
  if stdlib
    std_dir = File.join(root, ".stdlib")
    Dir.mkdir_p(std_dir)
    stdlib.each do |rel, text|
      full = File.join(std_dir, rel)
      Dir.mkdir_p(File.dirname(full))
      File.write(full, text)
    end
  end

  paths = ["lib"] + (std_dir ? [std_dir] : [] of String)
  project = Workspace::Project.new(root, paths, std_dir, "1.22.3", target)
  session = IDE::Session.new(project)
  yield session, root
ensure
  FileUtils.rm_rf(root) if root
end

private def diag_for(
  session : IDE::Session,
  root : String,
  rel : String,
  options : IDE::DiagnosticsOptions = IDE::DiagnosticsOptions.new,
) : IDE::DiagnosticsResult
  uri = VFS.uri_for(File.join(root, rel))
  state = session.document(uri).not_nil!
  session.diagnostics(state, options: options)
end

describe IDE::Diagnostics do
  describe "syntax errors" do
    it "reports no diagnostics on valid Crystal code and records acceptance" do
      with_diag_project({"src/a.cr" => "class Foo\n  def bar(x : Int32)\n    x + 1\n  end\nend\n"}) do |s, root|
        res = diag_for(s, root, "src/a.cr")
        res.diagnostics.should be_empty
        res.audit.accepted.should be >= 1
        res.audit.rejected.should eq 0
      end
    end

    it "reports CST ERROR and MISSING tokens, clamping multi-line spans and coalescing per line" do
      src = <<-CR
        def broken(
          x = 1
        end
        e = {
        CR
      with_diag_project({"src/a.cr" => src}) do |s, root|
        res = diag_for(s, root, "src/a.cr")
        res.diagnostics.should_not be_empty
        res.diagnostics.all?(&.code.==(IDE::Diagnostics::RULE_SYNTAX_ERROR)).should be_true
        res.diagnostics.all?(&.severity.error?).should be_true

        state = s.document(VFS.uri_for(File.join(root, "src/a.cr"))).not_nil!
        lines = res.diagnostics.map { |d| state.line_index.line_of(d.range.start) }
        # Coalesced: at most one syntax.error per line, each range within a single line.
        lines.uniq.size.should eq lines.size
        res.diagnostics.each do |d|
          start_line = state.line_index.line_of(d.range.start)
          end_pos = d.range.end > d.range.start ? d.range.end - 1_u32 : d.range.start
          state.line_index.line_of(end_pos).should eq start_line
        end
      end
    end

    it "checks active {% if %} branches and skips inactive branches" do
      src = <<-CR
        {% if flag?(:win32) %}
          def definitely_broken(
        {% elsif flag?(:linux) %}
          def active_broken(
        {% else %}
          def other_broken(
        {% end %}
        CR
      with_diag_project({"src/a.cr" => src}, target: "x86_64-unknown-linux-gnu") do |s, root|
        res = diag_for(s, root, "src/a.cr")
        res.diagnostics.size.should eq 1
        res.diagnostics[0].code.should eq IDE::Diagnostics::RULE_SYNTAX_ERROR
        state = s.document(VFS.uri_for(File.join(root, "src/a.cr"))).not_nil!
        state.line_index.line_of(res.diagnostics[0].range.start).should eq 3_u32
      end

      # Same inactive broken branch with valid active branch -> 0 errors.
      ok_src = <<-CR
        {% if flag?(:win32) %}
          def definitely_broken(
        {% elsif flag?(:linux) %}
          def valid_linux; 1; end
        {% end %}
        CR
      with_diag_project({"src/ok.cr" => ok_src}, target: "x86_64-unknown-linux-gnu") do |s, root|
        res = diag_for(s, root, "src/ok.cr")
        res.diagnostics.should be_empty
      end
    end

    it "abstains on unknown macro conditions and macro/lib fragments" do
      src = <<-CR
        {% if compare_versions(Crystal::VERSION, "1.0.0") >= 0 %}
          def maybe_valid; 1; end
        {% end %}

        {% begin %}
          def with_frag(a, {% if flag?(:linux) %}b = 1,{% end %} c = 2)
            a + c
          end
        {% end %}

        lib LibDemo
          {% if flag?(:linux) %}
            fun foo(x : Int32) : Int32
          {% end %}
        end
        CR
      with_diag_project({"src/a.cr" => src}, target: "x86_64-unknown-linux-gnu") do |s, root|
        res = diag_for(s, root, "src/a.cr")
        res.diagnostics.should be_empty
        res.audit.incomplete_reasons["syntax.unknown_macro_cond"]?.should eq 1
      end
    end

    it "abstains on valid expression-position jump brace literals while still flagging real errors" do
      valid = <<-CR
        def f(x)
          a = x || return {1, 2}
          b = x || return {} of String => Int32
          [1].each do |v|
            c = v || next {a, b}
            d = v || break {c, 0}
          end
        end
        CR
      with_diag_project({"src/valid.cr" => valid}) do |s, root|
        res = diag_for(s, root, "src/valid.cr")
        res.diagnostics.should be_empty
        res.audit.incomplete_reasons["syntax.known_grammar_gap"]?.should_not be_nil
      end

      invalid = "def g(x)\n  x || bar { a, b }\nend\n"
      with_diag_project({"src/invalid.cr" => invalid}) do |s, root|
        res = diag_for(s, root, "src/invalid.cr")
        res.diagnostics.size.should eq 1
        res.diagnostics[0].code.should eq IDE::Diagnostics::RULE_SYNTAX_ERROR
      end
    end
  end

  describe "unresolved requires" do
    it "accepts valid relative, glob, shard, and stdlib requires and flags missing ones" do
      files = {
        "src/app.cr" => <<-CR,
          require "./helper"
          require "./empty/*"
          require "./empty/**"
          require "json"
          require "my_shard"
          require "./missing_rel"
          require "./nope/*"
          require "missing_shard"
          CR
        "src/helper.cr"                => "module Helper; end\n",
        "lib/my_shard/src/my_shard.cr" => "module MyShard; end\n",
      }
      stdlib = {"json.cr" => "module JSON; end\n"}
      with_diag_project(files, stdlib: stdlib, empty_dirs: ["src/empty"]) do |s, root|
        res = diag_for(s, root, "src/app.cr")
        msgs = res.diagnostics.map(&.message)
        msgs.should eq [
          "can't find file './missing_rel'",
          "can't find file './nope/*'",
          "can't find file 'missing_shard'",
        ]
        res.diagnostics.all?(&.code.==(IDE::Diagnostics::RULE_UNRESOLVED_REQUIRE)).should be_true

        state = s.document(VFS.uri_for(File.join(root, "src/app.cr"))).not_nil!
        first_slice = state.text.byte_slice(res.diagnostics[0].range.start, res.diagnostics[0].range.size)
        first_slice.should eq %("./missing_rel")
      end
    end

    it "honors conditional requires and abstains on dynamic paths and unknown conditions" do
      src = <<-CR
        {% if flag?(:win32) %}
          require "./only_windows"
        {% end %}
        {% if flag?(:linux) %}
          require "./missing_linux"
        {% end %}
        {% if env("CUSTOM_REQ") %}
          require "./from_env"
        {% end %}
        require "./dynamic/\#{NAME}"
        CR
      with_diag_project({"src/a.cr" => src}, stdlib: {"prelude.cr" => ""}, target: "x86_64-unknown-linux-gnu") do |s, root|
        res = diag_for(s, root, "src/a.cr")
        res.diagnostics.map(&.message).should eq ["can't find file './missing_linux'"]
        res.audit.incomplete_reasons["require.unknown_cond"]?.should eq 1
        res.audit.incomplete_reasons["require.dynamic_path"]?.should eq 1
      end
    end

    it "abstains on missing bare requires when stdlib_dir is unavailable" do
      src = "require \"json\"\nrequire \"./still_missing\"\n"
      with_diag_project({"src/a.cr" => src}, stdlib: nil) do |s, root|
        res = diag_for(s, root, "src/a.cr")
        res.diagnostics.map(&.message).should eq ["can't find file './still_missing'"]
        res.audit.incomplete_reasons["require.no_stdlib"]?.should eq 1
      end
    end

    it "respects DiagnosticsOptions enabled, disabled_rules, and max_tier" do
      src = "require \"./missing\"\ndef broken(\n"
      with_diag_project({"src/a.cr" => src}, stdlib: {"prelude.cr" => ""}) do |s, root|
        full = diag_for(s, root, "src/a.cr")
        full.diagnostics.map(&.code).sort.should eq [
          IDE::Diagnostics::RULE_SYNTAX_ERROR,
          IDE::Diagnostics::RULE_UNRESOLVED_REQUIRE,
        ]

        no_req = diag_for(s, root, "src/a.cr", IDE::DiagnosticsOptions.new(disabled_rules: Set{IDE::Diagnostics::RULE_UNRESOLVED_REQUIRE}))
        no_req.diagnostics.map(&.code).should eq [IDE::Diagnostics::RULE_SYNTAX_ERROR]

        disabled = diag_for(s, root, "src/a.cr", IDE::DiagnosticsOptions.new(enabled: false))
        disabled.diagnostics.should be_empty

        tier0 = diag_for(s, root, "src/a.cr", IDE::DiagnosticsOptions.new(max_tier: 0))
        tier0.diagnostics.should be_empty
      end
    end
  end

  describe "declaration consistency" do
    it "flags incompatible type reopenings, constant collisions, and duplicate aliases while honoring valid forms" do
      bad = <<-CR
        class A; end
        module A; end

        struct B; end
        class B; end

        enum C; X; end
        class C; end

        alias D = Int32
        alias D = String

        class E; end
        alias E = Int32

        K = 1
        class K; end

        class Int32; end
        CR
      with_diag_project({"src/bad.cr" => bad}, stdlib: {"prelude.cr" => ""}) do |s, root|
        res = diag_for(s, root, "src/bad.cr")
        msgs = res.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_REOPEN_KIND_MISMATCH)).map(&.message)
        msgs.should contain "A is not a module, it's a class"
        msgs.should contain "B is not a class, it's a struct"
        msgs.should contain "C is not a class, it's a enum"
        msgs.should contain "alias D is already defined"
        msgs.should contain "can't alias E because it's already defined as a class"
        msgs.should contain "K is not a class, it's a constant"
        msgs.should contain "Int32 is not a class, it's a struct"
      end

      # Cross-file mismatch includes related information pointing to the first declaration.
      with_diag_project({
        "src/a.cr" => "class Shared; end\n",
        "src/b.cr" => "require \"./a\"\nmodule Shared; end\n",
      }) do |s, root|
        res = diag_for(s, root, "src/b.cr")
        res.diagnostics.size.should eq 1
        res.diagnostics[0].code.should eq IDE::Diagnostics::RULE_REOPEN_KIND_MISMATCH
        res.diagnostics[0].related.size.should eq 1
        res.diagnostics[0].related[0].file.should eq s.vfs.id_for(VFS.uri_for(File.join(root, "src/a.cr")))
      end

      # Valid forms: abstract/concrete reopening, implicit namespace prefix, alias target match,
      # file-private isolation, and mutually exclusive conditional branches.
      valid_files = {
        "src/a.cr" => <<-CR,
          abstract class Base; end
          class Base; end
          class Outer::Inner; end
          class Outer; end
          class Target; end
          alias AliasTarget = Target
          class AliasTarget; end
          private class LocalOnly; end
          {% if flag?(:linux) %}
            class Platform; end
          {% else %}
            module Platform; end
          {% end %}
          CR
        "src/b.cr" => "module LocalOnly; end\n",
      }
      with_diag_project(valid_files, target: "x86_64-unknown-linux-gnu") do |s, root|
        diag_for(s, root, "src/a.cr").diagnostics.should be_empty
        diag_for(s, root, "src/b.cr").diagnostics.should be_empty
      end
    end

    it "flags duplicate enum members, adding constants on reopen, and redefining Flags All" do
      bad = <<-CR
        enum Color
          Red
          Green
          Red
        end

        enum ReopenBad
          One
        end
        enum ReopenBad
          Two
        end

        @[Flags]
        enum Perms
          Read
          All = 1
        end
        CR
      with_diag_project({"src/bad.cr" => bad}) do |s, root|
        res = diag_for(s, root, "src/bad.cr")
        msgs = res.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_DUPLICATE_ENUM_MEMBER)).map(&.message)
        msgs.should eq [
          "enum 'Color' already contains a member named 'Red'",
          "can't reopen enum 'ReopenBad' and add more constants to it",
          "flags enum can't redefine All member. None and All are autogenerated",
        ]
      end

      valid = <<-CR
        enum Status
          {% if flag?(:linux) %}
            Ok = 1
          {% else %}
            Ok = 2
          {% end %}
        end
        enum Status
          def ok?
            self == Ok
          end
        end

        @[Flags]
        enum FlagsOk
          None = 0
          Read
        end

        lib LibC
          @[Flags]
          enum CFlags
            A = 1
            All = 1
          end
        end
        CR
      with_diag_project({"src/ok.cr" => valid}, target: "x86_64-unknown-linux-gnu") do |s, root|
        diag_for(s, root, "src/ok.cr").diagnostics.should be_empty
      end
    end

    it "flags duplicate parameter names across defs, macros, funs, procs, and blocks" do
      bad = <<-CR
        def f1(x, x); end
        def f2(a x, a y); end
        def f3(a x, b x); end
        def f4(x, &x); end
        def f5(*x, x); end
        def f6(x, **x); end
        class C
          def initialize(@x, @x); end
          def setup(@y, y); end
        end
        macro m1(x, x); end
        macro m2(a x, a y); end
        lib L
          fun c_fn(x : Int32, x : Int32) : Void
        end
        p = ->(x : Int32, x : Int32) { x }
        [1].each { |x, x| x }
        [{1, 2}].each { |(a, a)| a }
        CR
      with_diag_project({"src/bad.cr" => bad}) do |s, root|
        res = diag_for(s, root, "src/bad.cr")
        dup_diags = res.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_DUPLICATE_PARAM))
        dup_diags.size.should eq 14
        dup_diags.all? { |d| d.related.size == 1 }.should be_true
      end

      valid = <<-CR
        def ok1(a x, b y); end
        def ok2(*, x, y); end
        def ok3(&); end
        lib L
          fun unnamed(Int32, Int32) : Void
        end
        [{1, 2}].each { |(_, _)| 1 }
        CR
      with_diag_project({"src/ok.cr" => valid}) do |s, root|
        diag_for(s, root, "src/ok.cr").diagnostics.should be_empty
      end
    end

    it "flags invalid visibility modifiers while allowing valid private/protected targets" do
      bad = <<-CR
        protected class A; end
        protected module B; end
        protected struct C; end
        protected enum D; X; end
        protected lib E; end
        protected alias F = Int32
        protected CONST = 1
        protected macro m; end
        private class ::GlobalClass; end
        private ::GLOBAL_CONST = 1
        private alias ::GlobalAlias = Int32
        CR
      with_diag_project({"src/bad.cr" => bad}) do |s, root|
        res = diag_for(s, root, "src/bad.cr")
        vis = res.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_INVALID_VISIBILITY))
        vis.size.should eq 11
        vis.map(&.message).should contain "can only use 'private' for types"
        vis.map(&.message).should contain "can only use 'private' for constants"
        vis.map(&.message).should contain "can only use 'private' for macros"
        vis.map(&.message).should contain "can't declare private type in the global namespace"
      end

      valid = <<-CR
        module Outer; end
        private class Local; end
        private class ::Outer::Nested; end
        private CONST = 1
        private macro helper; end
        private def top_priv; end
        protected def top_prot; end
        class Box
          private getter x : Int32 = 1
          protected getter y : Int32 = 2
        end
        CR
      with_diag_project({"src/ok.cr" => valid}) do |s, root|
        diag_for(s, root, "src/ok.cr").diagnostics.should be_empty
      end
    end
  end

  describe "control-flow jumps" do
    it "flags break, next, and return outside valid enclosing scopes and inside ensure" do
      bad = <<-CR
        break
        next
        return
        class Box
          return 1
        end
        def f(x)
          break
          next
          x || break
          x || next 1
          p = -> { break }
          q = -> { next 1 }
          while false
            begin
              1
            ensure
              break
              next
              return 2
            end
          end
        end
        CR
      with_diag_project({"src/bad.cr" => bad}) do |s, root|
        res = diag_for(s, root, "src/bad.cr")
        jumps = res.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_INVALID_JUMP))
        jumps.map(&.message).should eq [
          "invalid break",
          "invalid next",
          "can't return from top level",
          "can't return from top level",
          "invalid break",
          "invalid next",
          "invalid break",
          "invalid next",
          "invalid break",
          "invalid next",
          "can't use break inside ensure",
          "can't use next inside ensure",
          "can't return from ensure",
        ]
      end

      valid = <<-CR
        macro emit_break
          break
        end
        fun c_callback(x : Int32) : Int32
          return x if x == 0
          x + 1
        end
        def ok(x)
          return 0 unless x
          p = -> { return 1 }
          while false
            break if x == 1
            next if x == 2
            x || break
            begin
              1
            rescue
              break
            end
          end
          until true
            next
          end
          [1].each do |v|
            break if v == 0
            next if v == 1
          end
          begin
            1
          ensure
            while false
              break
            end
            q = -> { return 2 }
          end
        end
        CR
      with_diag_project({"src/ok.cr" => valid}) do |s, root|
        diag_for(s, root, "src/ok.cr").diagnostics.should be_empty
      end
    end
  end

  describe "declaration macro diagnostics" do
    it "reports confirmed macro raises across inline macros, macro calls, AST node raises, and hooks" do
      src = <<-CR
        {% raise "inline boom" %}

        macro check_arg(x)
          {% x.raise "bad arg" %}
        end
        check_arg Foo

        macro fail_here
          {% raise "call boom" %}
        end
        fail_here

        module Guarded
          macro included
            {% raise "included boom" %}
          end
        end

        class Victim
          include Guarded
        end

        class Checked
          macro finished
            {% raise "finished boom" %}
          end
        end
        CR
      with_diag_project({"src/app.cr" => src}, target: "x86_64-unknown-linux-gnu") do |s, root|
        res = diag_for(s, root, "src/app.cr")
        raises = res.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_MACRO_RAISE))
        raises.map(&.message).should eq [
          "inline boom",
          "bad arg",
          "call boom",
          "included boom",
          "finished boom",
        ]

        # `x.raise` highlights the caller argument `Foo` directly and links to the macro def.
        state = s.document(VFS.uri_for(File.join(root, "src/app.cr"))).not_nil!
        bad_arg = raises.find! { |d| d.message == "bad arg" }
        state.text.byte_slice(bad_arg.range.start, bad_arg.range.size).should eq "Foo"
        bad_arg.related.size.should eq 1

        # Rebuilding DefMap with a warm ExpansionCache still preserves confirmed macro.raise diagnostics.
        s.primary_index.invalidate_maps
        res2 = diag_for(s, root, "src/app.cr")
        res2.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_MACRO_RAISE)).map(&.message).should eq [
          "inline boom",
          "bad arg",
          "call boom",
          "included boom",
          "finished boom",
        ]
      end
    end

    it "abstains on inactive macro raises, unsupported macro features, and incomplete-type cascades" do
      src = <<-CR
        {% if flag?(:win32) %}
          {% raise "windows only" %}
        {% end %}

        {% if env("CUSTOM_UNSUPPORTED_ENV") %}
          class EnvBranch; end
        {% end %}

        class Partial
          {% if env("UNKNOWN_GUARD") %}
            def generated; end
          {% end %}

          macro finished
            {% unless @type.has_method?(:generated) %}
              {% raise "should abstain because Partial is incomplete" %}
            {% end %}
          end
        end
        CR
      with_diag_project({"src/ok.cr" => src}, target: "x86_64-unknown-linux-gnu") do |s, root|
        res = diag_for(s, root, "src/ok.cr")
        res.diagnostics.select(&.code.==(IDE::Diagnostics::RULE_MACRO_RAISE)).should be_empty
      end
    end

    it "reports deterministic macro argument-binding errors while honoring valid overloads and def coexistence" do
      bad = <<-CR
        macro pair(a, b)
        end
        pair 1

        macro single(a)
        end
        single 1, 2
        single 1, bogus: 2

        macro named_only(*, key)
        end
        named_only

        macro with_opts(a, **opts)
        end
        with_opts 1, a: 2

        macro variadic(*args)
        end
        variadic args: 1

        macro overloaded(a)
        end
        macro overloaded(a, b, c)
        end
        overloaded 1, 2
        CR
      with_diag_project({"src/bad.cr" => bad}) do |s, root|
        res = diag_for(s, root, "src/bad.cr")
        pairs = res.diagnostics.map { |d| {d.code, d.message} }
        pairs.should eq [
          {IDE::Diagnostics::RULE_MACRO_ARITY, "wrong number of arguments for macro 'pair' (given 1, expected 2)"},
          {IDE::Diagnostics::RULE_MACRO_ARITY, "wrong number of arguments for macro 'single' (given 2, expected 1)"},
          {IDE::Diagnostics::RULE_MACRO_UNKNOWN_NAMED_ARG, "no parameter named 'bogus'"},
          {IDE::Diagnostics::RULE_MACRO_MISSING_ARG, "missing argument: key"},
          {IDE::Diagnostics::RULE_MACRO_ARITY, "argument for parameter 'a' already specified"},
          {IDE::Diagnostics::RULE_MACRO_ARITY, "named argument 'args' targets a splat parameter of macro 'variadic'"},
          {IDE::Diagnostics::RULE_MACRO_ARITY, "no overload matches macro 'overloaded' with 2 positional arguments"},
        ]
        res.diagnostics.all? { |d| !d.related.empty? }.should be_true
      end

      valid = <<-CR
        def both(x); x; end
        macro both(a, b); end
        both 1

        macro outer_m(a); end
        class Box
          def self.cls_fn(x); x; end
          macro cls_fn(a, b); end
          cls_fn 1

          macro outer_m(a, b); end
          outer_m 1
        end

        macro m(a, b); end
        m *ARGS
        CR
      with_diag_project({"src/ok.cr" => valid}) do |s, root|
        diag_for(s, root, "src/ok.cr").diagnostics.should be_empty
      end
    end
  end
end

require "../support/prelude"

describe "native call and name diagnostics" do
  it "distinguishes dispatch, argument shape, access and constant errors" do
    src = <<-CR
      class Widget
        private class Hidden; end
        def render(x : Int32); end
        def paint(*, color); end
        def run; end
        private def secret; end
        protected def internal; end
      end
      w = Widget.new
      w.rendr
      w.render
      w.run(extra: 1)
      w.paint
      w.render("bad")
      w.secret
      w.internal
      Widget::Hidden
      MissingWidget
      maybe = rand > 0 ? w : nil
      maybe.run
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      ds = diag_for(s, root, "src/app.cr").diagnostics
      ds.map(&.code).sort.should eq %w(call.undefined_method call.arity call.unknown_named_arg call.missing_named_arg call.no_overload call.private_method call.protected_method name.private_type name.undefined_constant call.uncovered_union).sort
      ds.find(&.code.==("call.undefined_method")).not_nil!.message.should contain("Did you mean 'render'?")
    end
  end

  it "checks generated constructors and abstains on uncertain dispatch" do
    src = <<-CR
      enum Small : UInt8
        X
      end
      class Box
        def []=(key : Int32, value : String); end
        def test(x : Box | Nil)
          x.test(nil)
        end
      end
      a = Box.new
      a[1] = "ok"
      a[1], a[2] = "ok", "ok"
      Small.new(1)
      Box.new(1)
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.map(&.code).should eq ["call.arity"]
    end
  end
end

describe "union argument coverage" do
  it "reports a missing argument alternative only when no overload accepts it" do
    src = <<-CR
      class Receiver
        def accept(x : String); end
        def both(x : String); end
        def both(x : Nil); end
      end
      x = rand > 0 ? "hello" : nil
      r = Receiver.new
      r.accept(x)
      r.both(x)
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.map(&.code).should eq ["call.uncovered_union"]
    end
  end
end

describe "type restrictions" do
  it "checks return values, typed locals, ivar initializers and later writes" do
    src = <<-CR
      class Example
        @value : Int32 = "wrong"
        def set : String
          @value = "wrong"
          n : Int32 = "wrong"
          n = "wrong"
          42
        end
        def never : NoReturn; 42; end
        def self.number : Int64
          1
        end
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      ds = diag_for(s, root, "src/app.cr").diagnostics
      ds.map(&.code).sort.should eq %w(type.assign_mismatch type.assign_mismatch type.assign_mismatch type.assign_mismatch type.return_mismatch type.return_mismatch type.return_mismatch)
      ds.select(&.code.==("type.assign_mismatch")).each do |d|
        src.byte_slice(d.range.start, d.range.size).should eq %("wrong")
      end
      options = IDE::DiagnosticsOptions.new(max_tier: 4)
      diag_for(s, root, "src/app.cr", options).diagnostics.should be_empty
    end
  end

  it "respects discarded returns, self, assignment conversions and incomplete bodies" do
    src = <<-CR
      abstract class Base
        abstract def describe : String
      end
      class Example
        def self.make : self; new; end
        def self.all : Array(self); [new]; end
        def discard : Nil; 1; end
        def void : Void; 1; end
        def stub : String; end
        def converted : UInt8
          x : UInt8 = 1
          x
        end
        def stop : String; raise "stop"; end
        def dynamic : String; {{ "ok" }}; end
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.should be_empty
    end
  end

  it "checks exact and minimum generic arity without rejecting bare and variadic types" do
    src = <<-CR
      class Pair(A, B); end
      class PackArgs(A, *B); end
      Pair(Int32)
      Pair(Int32, String, Int32)
      PackArgs()
      PackArgs(Int32)
      PackArgs(Int32, String, Bool)
      Pair
      Tuple()
      NamedTuple(a: Int32)
      Union(Int32, String)
      Proc(Nil)
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      ds = diag_for(s, root, "src/app.cr").diagnostics.select(&.code.==("type.generic_arity"))
      ds.map { |d| src.byte_slice(d.range.start, d.range.size) }.should eq ["Pair(Int32)", "Pair(Int32, String, Int32)", "PackArgs()"]
    end
  end

  it "aborts a cancelled diagnostic pass and recomputes on the same document" do
    with_diag_project({"src/app.cr" => "def f : String; 1; end"}, PRELUDE_FILES) do |s, root|
      begin
        Cooperative.arm(0.seconds, interval: 1) { true }
        expect_raises(Cooperative::Abort) { diag_for(s, root, "src/app.cr") }
      ensure
        Cooperative.disarm
      end
      diag_for(s, root, "src/app.cr").diagnostics.map(&.code).should eq ["type.return_mismatch"]
    end
  end
end

describe "top-level method calls" do
  it "checks bare, qualified and nested calls against program overloads" do
    src = <<-CR
      def double(n : Int32); n * 2; end
      def paint(*, color); end
      def ping; end
      private def local_only(x); end
      result = double("bad")
      double()
      ::double "wrong"
      paint()
      ping(extra: 1)
      local_only()
      def caller
        double "wrong"
      end
      class Wrapper
        def run
          ::double("bad")
        end
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      ds = diag_for(s, root, "src/app.cr").diagnostics
      ds.map(&.code).sort.should eq %w(call.no_overload call.arity call.no_overload call.missing_named_arg call.unknown_named_arg call.arity call.no_overload call.no_overload).sort
      ds.select(&.code.==("call.no_overload")).each do |d|
        d.message.should contain("no overload matches 'double'")
        d.related.size.should eq 1
      end
    end
  end

  it "checks witnessed argument unions and respects overload coverage" do
    src = <<-CR
      def accept(x : String); end
      def both(x : String); end
      def both(x : Nil); end
      x = rand > 0 ? "hello" : nil
      accept(x)
      both(x)
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.map(&.code).should eq ["call.uncovered_union"]
    end
  end

  it "abstains on implicit receivers, fallback overloads and unknown inputs" do
    src = <<-CR
      def draw(n : Int32); end
      private def draw(n : String); end
      draw(1)
      draw("ok")
      def visit(n : Int32); end
      class Example
        def visit(n : String); end
        def run; visit(1); end
      end
      def wrapper(x)
        visit(x)
      end
      def inside
        with Example.new yield
      end
      inside { visit("ok") }
      def size(x : Int32); end
      def apply(&block : String -> Int32)
        yield "a"
      end
      apply(&.size)
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.should be_empty
    end
  end
end

describe "incomplete structural types" do
  it "abstains on unspecialized splats and nested recursive alias references" do
    src = <<-CR
      alias Tree = Int32 | Tuple(Symbol, Array(Tree))
      def pair(*args : *Tuple(String, Int32)) : Tuple(String, Int32)
        args
      end
      def options(**opts) : NamedTuple(value: Int32)
        opts
      end
      def build
        tree : Tree = {:add, [1, 2] of Tree}
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      result = diag_for(s, root, "src/app.cr")
      result.diagnostics.should be_empty
      result.audit.incomplete_reasons["type.open_restriction"].should eq 3
    end
  end
end

describe "top-level overload evidence" do
  it "isolates only conditional files without possible program overloads" do
    source = "require \"adapter\"\ndef accept(n : Int32); end\naccept(\"bad\")"
    guard = "{% skip_file if Missing::VERSION > 0 %}\n"
    [
      {"module Adapter; end", true},
      {"def accept(n : String); end", false},
      {"require \"./overloads\"\nmodule Adapter; end", false},
      {"{{ run \"generator\" }}\nmodule Adapter; end", false},
    ].each do |suffix, isolated|
      stdlib = PRELUDE_FILES.merge({"adapter.cr" => guard + suffix, "overloads.cr" => "def another; end"})
      with_diag_project({"src/app.cr" => source}, stdlib) do |s, root|
        result = diag_for(s, root, "src/app.cr")
        state = s.document(VFS.uri_for(File.join(root, "src/app.cr"))).not_nil!
        map = s.index.def_map_for(state.id)
        map.declarations_incomplete?(Semantics::DefMap::PROGRAM).should eq(!isolated)
        if isolated
          map.declarations_incomplete?(map.lookup_path_raw("Adapter").not_nil!).should be_true
          result.diagnostics.map(&.code).should eq ["call.no_overload"]
        else
          result.diagnostics.should be_empty
        end
      end
    end
  end

  it "checks known program methods but abstains on incomplete receiver declarations and fields" do
    src = <<-CR
      module Generator
        macro load
          {{ run "generator" }}
        end
      end
      Generator.load
      def accept(x : Int32); end
      accept("bad")
      def wrong : Int32; "bad"; end
      local : Int32 = "bad"
      class Partial
        Generator.load
        def observe(x : Int32); end
        def check; observe("bad"); end
        @field : Int32
        def initialize; @field = "bad"; end
        def wrong : Int32; "bad"; end
        def wrong_local; local : Int32 = "bad"; end
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      result = diag_for(s, root, "src/app.cr")
      result.diagnostics.map(&.code).sort.should eq [
        "call.no_overload", "type.assign_mismatch", "type.assign_mismatch", "type.return_mismatch", "type.return_mismatch",
      ]
      result.audit.incomplete_reasons["calls.implicit_dispatch"].should be > 0
    end
  end

  it "checks visible argument shapes across external generators without assuming missing methods" do
    [%({{ run "generator" }}), %({{ system "generator" }}), "{{ `generator` }}"].each do |generator|
      src = <<-CR
        #{generator}
        def accept(x : Int32); end
        def paint(*, color); end
        def ping; end
        accept 1, 2
        ::accept "bad"
        paint()
        ping(extra: 1)
        accept 1
        unknown_method(2)
        def wrapper(x); accept(x); end
        class Example
          def helper(x : Int32); end
          def run
            helper("bad")
            accept("bad")
          end
        end
        CR
      with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
        result = diag_for(s, root, "src/app.cr")
        result.diagnostics.map(&.code).sort.should eq %w(call.arity call.missing_named_arg call.no_overload call.no_overload call.no_overload call.unknown_named_arg)
      end
    end
  end

  it "abstains on overloads mentioned in generator input and preserves unrelated diagnostics" do
    src = <<-CR
      def accept(x : Int32); end
      def paint(x : Int32); end
      def check(x : Int32); end
      macro emit(name)
        {{ run "generator", name }}
      end
      emit("paint")
      {{ system("printf 'def accept(x : String); end'") }}
      accept("ok")
      paint("ok")
      check("bad")
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      2.times do |i|
        s.primary_index.invalidate_maps if i > 0
        result = diag_for(s, root, "src/app.cr")
        result.diagnostics.map(&.code).should eq ["call.no_overload"]
        result.diagnostics.first.message.should contain("'check'")
      end
      s.primary_index.expansion_cache.hits.should be >= 2
    end
  end

  it "checks restrictions on uniquely resolved calls but abstains on unknown dispatch" do
    src = <<-CR
      {{ run "generator" }}
      def number : Int32; 1; end
      def wrong : String; number; end
      def uncertain : String; generated; 1; end
      generated_call(1)
      local : String = number
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      result = diag_for(s, root, "src/app.cr")
      result.diagnostics.map(&.code).sort.should eq %w(type.assign_mismatch type.return_mismatch)
      result.audit.incomplete_reasons["type.incomplete_body"].should be > 0
    end
  end

  it "abstains on truncated families, incomplete includes and visible fallback overloads" do
    overloads = (1..Types::CallResolver::MAX_CANDIDATES).map do |i|
      "class Input#{i}; end\ndef accept(x : Input#{i}); end"
    end
    src = <<-CR
      {{ run "generator" }}
      #{overloads.join("\n")}
      def accept(x : String); end
      accept("ok")
      def helper(x : String); end
      class Wrapper
        def helper(x : Int32); end
        def run; helper("ok"); end
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.should be_empty
    end

    src = <<-CR
      {{ run "generator" }}
      module Extensions
        {{ run "other" }}
      end
      include Extensions
      def accept(x : Int32); end
      accept("ok")
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.should be_empty
    end
  end

  it "keeps conditional declarations uncertain alongside external generators in either order" do
    generator = %({{ run "generator" }})
    conditional = %({% if env("FEATURE") %}def accept(x : String); end{% end %})
    [{generator, conditional}, {conditional, generator}].each do |first, last|
      src = %(def accept(x : Int32); end\n#{first}\n#{last}\naccept("bad"))
      with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
        diag_for(s, root, "src/app.cr").diagnostics.should be_empty
      end
    end
  end

  it "allows a public overload to satisfy a failed file-private match" do
    src = <<-CR
      require "./shared"
      private def accept(n : Int32); end
      accept("ok")
      CR
    files = {"src/app.cr" => src, "src/shared.cr" => "def accept(n : String); end"}
    with_diag_project(files, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.should be_empty
    end
  end

  it "suppresses mismatches when a failed macro could add an overload" do
    src = <<-CR
      def accept(x : Int32); end
      {% if env("FEATURE") %}
        def accept(x : String); end
      {% end %}
      accept("value")
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      result = diag_for(s, root, "src/app.cr")
      result.diagnostics.should be_empty
      result.audit.incomplete.should be > 0
    end
  end
end

describe "implicit method diagnostics" do
  it "checks complete instance, class, inherited, included and program overloads" do
    src = <<-CR
      def outer(n : Int32); end
      module Features
        def feature(*, label : String); end
      end
      class Base
        def inherited(n : Int32); end
      end
      class Example < Base
        include Features
        private def helper(n : Int32); end
        def run
          helper(1)
          helper("bad")
          helper(1, 2)
          inherited("bad")
          feature()
          outer("bad")
          value = rand > 0 ? 1 : nil
          helper(value)
        end
        def self.make(n : Int32); end
        def self.test
          make("bad")
          make(1, extra: 2)
        end
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      ds = diag_for(s, root, "src/app.cr").diagnostics
      ds.map(&.code).sort.should eq %w(call.no_overload call.arity call.no_overload call.missing_named_arg call.no_overload call.uncovered_union call.no_overload call.unknown_named_arg).sort
    end
  end

  it "respects top-level fallback, subtype overloads and method_missing" do
    src = <<-CR
      def match_it(x : String); end
      class Parent
        def visit(x : Int32); end
        def run; visit("ok"); end
      end
      class Child < Parent
        def visit(x : String); end
      end
      class Wrapper
        def match_it(x : Int32); end
        def run; match_it("ok"); end
      end
      class Dynamic
        macro method_missing(call)
          nil
        end
        def handle(n : Int32); end
        def run; handle("ok"); end
      end
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      diag_for(s, root, "src/app.cr").diagnostics.should be_empty
    end
  end
end

describe "diagnostics with the installed standard library" do
  it "reports and clears unsaved errors with native and unknown environment inputs" do
    bad = <<-CR
      def add(a : String, b : String) : String
        a + b
      end
      add(1, 2)
      def read_size(value); value.size; end
      read_size(1)
      def example : String
        42
      end
      x : String = 42
      CR
    good = bad.gsub("42", %("ok")).sub("add(1, 2)", %(add("a", "b"))).sub("read_size(1)", %(read_size("ok")))
    %w(loose virtual target isolated).each do |mode|
      root = File.tempname("opal-stdlib")
      Dir.mkdir(root)
      begin
        if mode.in?("target", "isolated")
          File.write(File.join(root, "shard.yml"), "name: demo\ntargets:\n  demo:\n    main: app.cr\n")
          File.write(File.join(root, "app.cr"), "")
        end
        path = File.join(root, mode == "isolated" ? "other.cr" : "app.cr")
        File.write(path, good)
        project = Workspace::Project.detect(root)
        if mode == "virtual"
          std = project.stdlib_dir.not_nil!
          project = Workspace::Project.new(root, ["lib", std], std, project.crystal_version, "x86_64-unknown-linux-gnu")
        end
        session = IDE::Session.new(project)
        uri = VFS.uri_for(path)
        session.open(uri, good)
        state = session.change(uri, bad).state.not_nil!
        result = session.diagnostics(state)
        if mode == "isolated"
          result.audit.incomplete_reasons["type.incomplete_view"].should eq 3
          options = IDE::DiagnosticsOptions.new(disabled_rules: Set{"type.assign_mismatch", "type.generic_arity"})
          audit = session.diagnostics(state, options: options).audit
          audit.incomplete_reasons["type.incomplete_view"].should eq 1
          audit.incomplete_by_rule["type.return_mismatch"].should eq 1
          audit.incomplete_by_rule["type.assign_mismatch"].should eq 0
          audit.incomplete_by_rule["type.generic_arity"].should eq 0
          result.diagnostics.map(&.code).should eq ["call.no_overload"]
        else
          result.diagnostics.map(&.code).sort.should eq %w(call.no_overload call.undefined_method type.assign_mismatch type.return_mismatch)
        end
        session.diagnostics(session.change(uri, good).state.not_nil!).diagnostics.should be_empty
        File.read(path).should eq good
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end
end

describe "resuming diagnostic checks" do
  it "rolls back an interrupted require check without duplicating earlier findings" do
    src = %(require "./one"\nrequire "./two"\n)
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      state = s.document(VFS.uri_for(File.join(root, "src/app.cr"))).not_nil!
      scan = s.diagnostic_scan(state, options: IDE::DiagnosticsOptions.new(max_tier: 1))
      checkpoints = 0
      begin
        Cooperative.arm(1.minute, interval: 1) do
          checkpoints += 1 if scan.completed_checks == 1
          checkpoints == 3
        end
        expect_raises(Cooperative::Abort) { scan.run }
      ensure
        Cooperative.disarm
      end
      result = scan.run
      result.diagnostics.map(&.code).should eq ["workspace.unresolved_require"] * 2
      result.audit.rejected.should eq 2
    end
  end

  it "retains completed bodies and discards partial diagnostics and audit evidence" do
    src = String.build do |io|
      io << "require \"./missing\"\n"
      io << "def visit(x); x.absent; end\nvisit(1)\nvisit(2)\n"
      60.times { |i| io << "def m#{i}; 1.wrong; 1.also_wrong; end\n" }
      io << "def last : String; 1; end\n"
    end
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      state = s.document(VFS.uri_for(File.join(root, "src/app.cr"))).not_nil!
      scan = s.diagnostic_scan(state, options: IDE::DiagnosticsOptions.new)
      3.times do
        before = scan.completed_checks
        begin
          Cooperative.arm(1.minute, interval: 1) { scan.completed_checks >= before + 15 }
          expect_raises(Cooperative::Abort) { scan.run }
        ensure
          Cooperative.disarm
        end
        scan.completed_checks.should eq before + 15
      end
      resumed = scan.run
      fresh = s.diagnostics(state)
      resumed.diagnostics.should eq fresh.diagnostics
      resumed.diagnostics.count(&.code.==("call.undefined_method")).should eq 121
      resumed.audit.by_rule.should eq fresh.audit.by_rule
      resumed.audit.accepted.should eq fresh.audit.accepted
      resumed.audit.incomplete_reasons.should eq fresh.audit.incomplete_reasons
    end
  end
end

describe "unfinished call arguments" do
  it "abstains on adjacent recovery nodes for methods and macros" do
    definitions = <<-CR
      class Env
        macro add_env(name); end
        def self.add(name); end
      end
      CR
    ["Env.add_env", "Env.add", "x = Env.add"].each do |call|
      [":", "(", "@"].each do |token|
        source = "#{definitions}\n#{call} \t#{token}\n"
        with_diag_project({"src/app.cr" => source}, PRELUDE_FILES) do |s, root|
          result = diag_for(s, root, "src/app.cr")
          result.diagnostics.map(&.code).should eq ["syntax.error"]
          reason = call == "Env.add_env" ? "macro_call.syntax_error" : "calls.syntax_error"
          result.audit.incomplete_reasons[reason].should be > 0
        end
      end
    end
  end

  it "retains arity errors across statement boundaries" do
    {"macro add_env(name); end" => "macro.arity", "def self.add_env(name); end" => "call.arity"}.each do |decl, code|
      ["", "\n:", "; :"].each do |suffix|
        source = "class Env\n  #{decl}\nend\nEnv.add_env#{suffix}\n"
        with_diag_project({"src/app.cr" => source}, PRELUDE_FILES) do |s, root|
          result = diag_for(s, root, "src/app.cr")
          result.diagnostics.map(&.code).should contain(code)
        end
      end
    end
  end
end

describe "block requirements" do
  it "checks implicit yield across control flow and keeps plain and yielding overloads distinct" do
    src = <<-'CR'
      class Visitor
        def visit; yield; end
        def conditional; yield if false; end
        def nested; visit { yield }; end
        def scoped; with self yield; end
        def interpolated; "#{yield}"; end
        def plain; "yield"; end
        def overloaded; 1; end
        def overloaded; yield; end
        def reverse; yield; end
        def reverse; 2; end
      end
      v = Visitor.new
      v.visit
      v.conditional
      v.nested
      v.scoped
      v.interpolated
      v.visit { 1 }
      v.plain
      v.overloaded
      v.overloaded { 2 }
      v.reverse
      v.reverse { 2 }
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      ds = diag_for(s, root, "src/app.cr").diagnostics
      ds.map(&.message).should eq %w(visit conditional nested scoped interpolated).map { |name| "'#{name}' is expected to be invoked with a block, but no block was given" }
      ds.all?(&.code.==("call.arity")).should be_true
    end
  end
end

describe "diagnostics for observed argument types" do
  it "binds named and positional arguments and reports one site for several failing shapes" do
    src = <<-CR
      def inspect_value(label, value)
        value.nonexistent
      end
      inspect_value(1, "s")
      inspect_value(1, "s")
      inspect_value(value: 1, label: "s")
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      result = diag_for(s, root, "src/app.cr")
      result.diagnostics.map(&.code).should eq ["call.undefined_method"]
      result.diagnostics.first.message.should contain("for String")
      result.audit.by_rule["call.undefined_method"].should eq 2
    end
  end

  it "checks only witnessed calls and keeps declaration contradictions visible" do
    src = <<-CR
      def dormant(x); x.absent; end
      def wrapper; dormant(1); end
      def guarded(x); x.absent if false; end
      guarded(1)
      def wrong : Int32; "bad"; end
      class Box
        def check(x); x.absent; end
      end
      Box.new.check(1)
      CR
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      result = diag_for(s, root, "src/app.cr")
      result.diagnostics.map(&.code).should eq %w(type.return_mismatch call.undefined_method)
      result.diagnostics.last.message.should contain("for Int32")
    end
  end

  it "abstains on further shapes when the bounded scan is exhausted" do
    src = String.build do |io|
      17.times { |i| io << "def visit#{i}(x); x.absent; end\nvisit#{i}(1)\n" }
    end
    with_diag_project({"src/app.cr" => src}, PRELUDE_FILES) do |s, root|
      result = diag_for(s, root, "src/app.cr")
      result.diagnostics.size.should eq 16
      result.audit.incomplete_reasons["calls.specialization_budget"].should eq 1
    end
  end

  # Regression coverage for #105: keyword/string external params, escaped macro
  # tags with nested interpolation, and non-incomplete keyword-field records.
  it "accepts keyword/string external params and escaped macro tags and checks real errors on keyword-field records" do
    valid = <<-'CR'
      def f(end _end = 1, when _when = 2, nil? _n = false, "foo bar" _s = "a")
        {_end, _when, _n, _s}
      end

      struct BigDemo
        {% for n in [8, 16] %}
          def to_i{{ n }} : Int{{ n }}
            \{% if Int{{ n }} == Int8 %}
              0_i8
            \{% else %}
              0_i16
            \{% end %}
          end
        {% end %}
      end
      CR
    with_diag_project({"src/valid.cr" => valid}, PRELUDE_FILES) do |s, root|
      res = diag_for(s, root, "src/valid.cr")
      res.diagnostics.should be_empty
      res.audit.incomplete_reasons["syntax.known_grammar_gap"]?.should be_nil
    end

    dup = <<-CR
      def g("foo" a = 1, foo b = 2)
        {a, b}
      end
      CR
    with_diag_project({"src/dup.cr" => dup}, PRELUDE_FILES) do |s, root|
      res = diag_for(s, root, "src/dup.cr")
      res.diagnostics.map(&.code).should eq ["decl.duplicate_param"]
    end

    rec = <<-'CR'
      macro record(name, *properties)
        struct {{ name.id }}
          {% for property in properties %}
            {% if property.is_a?(TypeDeclaration) %}
              getter {{ property.var.id }} : {{ property.type }}
            {% else %}
              getter :{{ property.id }}
            {% end %}
          {% end %}
          def initialize({{ properties.map { |f| "@#{f.id}".id }.splat }})
          end
          {{ yield }}
          def copy_with({{ properties.map { |p| p.is_a?(TypeDeclaration) ? "#{p.var.id} _#{p.var.id} = @#{p.var.id}".id : "#{p.id} _#{p.id} = @#{p.id}".id }.splat }})
            self
          end
        end
      end

      module Box
        record Span, start : Int32, end : Int32 do
          def len : Int32
            self.end - start
          end
        end

        def self.use(s : Span)
          s.copy_with(end: 2)
          s.missing_method
        end
      end
      CR
    with_diag_project({"src/rec.cr" => rec}, PRELUDE_FILES) do |s, root|
      res = diag_for(s, root, "src/rec.cr")
      res.diagnostics.map(&.code).should eq ["call.undefined_method"]
      res.diagnostics.first.message.should contain("missing_method")
    end
  end
end
