require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

private TYPE_DEF_APP = {
  "src/app.cr" => <<-CR,
    class Point
      @x : Int32 = 0

      def x_value
        @x
      end

      def self.origin : Point
        new
      end
    end

    class Point
      def y; end
    end

    struct Pair(A, B)
    end

    def find(n : Int32) : Point?
      n > 0 ? Point.new : nil
    end

    def run(points : Array(Point))
      p = Point.new
      maybe = find(1)
      names = points.map { |pt| pt.x_value }
      pair = Pair(Int32, String).new
      tup = {1, "a"}
      Point.origin
      Point
      cls = Point
      what = unknown_call
      p
    end
    CR
}

private def type_defs(c : FeatureClient, needle : String, shift = 0) : Array({String, Int32})
  c.locations("textDocument/typeDefinition", "src/app.cr", needle, shift).map { |l| {File.basename(l.path), l.line} }
end

# 0-based lines.
private def definition_lines(c, needle, shift = 0) : Array(Int32)
  c.locations("textDocument/definition", "src/calls.cr", needle, shift, open: true).map(&.line.pred)
end

# 0-based lines.
private def nav_lines(c, method, needle, shift = 0) : Array(Int32)
  c.locations(method, "src/nav.cr", needle, shift, open: true).map(&.line.pred).sort
end

describe "definition of locals" do
  it "goes to local definitions and hovers locals" do
    with_client(LOCALS_APP) do |c|
      u = c.open("src/app.cr")
      d = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "message\n    end", 0)})
      d[0]["range"]["start"].should eq JSON.parse(%({"line":6,"character":6}))
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "times.times")})
      h["contents"]["value"].as_s.should eq "```crystal\ntimes : Int32\n```\n\nparameter"
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "i.to_s")})
      h["contents"]["value"].as_s.should contain("block argument")
    end
  end
end

describe "definition of types" do
  it "goes to type definitions across files and shards" do
    with_client(APP) do |c|
      u = c.open("src/app.cr")
      # `Dep::Base` superclass → shard file.
      defs = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "Base")})
      defs[0]["uri"].should eq c.uri("lib/dep/src/dep.cr")
      defs[0]["range"]["start"]["line"].should eq 2
      # Cursor on `Dep` of `Dep::Base` resolves only the prefix.
      defs = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "Dep::Base")})
      defs[0]["range"]["start"]["line"].should eq 0
      # Relative path from inside App::Service resolves through App.
      defs = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "User)")})
      defs[0]["uri"].should eq c.uri("src/models/user.cr")
      # Constants.
      defs = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "ROLE")})
      defs[0]["range"]["start"]["line"].should eq 3
    end
  end
end

describe "definition through inferred receivers" do
  it "hovers and navigates method calls through inferred receivers" do
    with_client(TYPED_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "name\n    end")})
      h["contents"]["value"].as_s.should contain("def App::User#name() : String")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "size")})
      h["contents"]["value"].as_s.should contain("→ `Int32`")
      d = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "name\n    end")})
      d[0]["uri"].should eq u
      d[0]["range"]["start"]["line"].should eq 3
      # `new` inside `self.build` resolves on the class side.
      d = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "first\n")})
      d[0]["uri"].as_s.should end_with("enumerable.cr")
    end
  end
end

describe "definition of overloaded calls" do
  it "goes to the viable overload definitions" do
    with_client(CALLS_APP, PRELUDE_FILES) do |c|
      definition_lines(c, "gets(10)").size.should eq 1
      definition_lines(c, "gets(value)").size.should eq 4
    end
  end
end

describe "definition of macro calls" do
  it "goes to macros of the enclosing type, its superclass, and its includes" do
    with_client(MACRO_CALL_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.locations("textDocument/definition", "src/app.cr", "namespace :dian").map(&.line).should eq [3]
      c.locations("textDocument/definition", "src/app.cr", "mixed_in :m").map(&.line).should eq [8]
      c.locations("textDocument/definition", "src/app.cr", "own :o").map(&.line).should eq [15]
      c.locations("textDocument/definition", "src/app.cr", "Base.namespace", 5).map(&.line).should eq [3]
    end
  end
end

describe "definition with a def and a macro of the same name" do
  it "goes to the nearer one, a macro winning at its own level" do
    with_client(MACRO_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      # A subclass def hides the superclass's macro.
      c.locations("textDocument/definition", "src/app.cr", "foo 1").map(&.line).should eq [7]
      # A subclass macro hides the superclass's def.
      c.locations("textDocument/definition", "src/app.cr", "foo 2").map(&.line).should eq [19]
      # Same level: the macro wins.
      c.locations("textDocument/definition", "src/app.cr", "bar 3").map(&.line).should eq [29]
      # An extended module's def does not hide a macro.
      c.locations("textDocument/definition", "src/app.cr", "foo 4").map(&.line).should eq [41]
      # The same from an explicit type receiver.
      c.locations("textDocument/definition", "src/app.cr", "SubA.foo 5", 5).map(&.line).should eq [7]
    end
  end
end

describe "implementation" do
  it "finds implementations of abstract defs, calls, and types" do
    with_client(NAV_APP, PRELUDE_FILES) do |c|
      nav_lines(c, "textDocument/implementation", "area : Int32\n\n  def", 0).should eq [9, 15]
      # On a call to an abstract def: only concrete implementations (not the abstract def itself).
      nav_lines(c, "textDocument/implementation", "area\n  s.describe").should eq [9, 15]
      # On a call to a concrete def: the target plus its overrides.
      nav_lines(c, "textDocument/implementation", "describe\n  io.gets").should eq [3]
      nav_lines(c, "textDocument/implementation", "Shape\n  abstract", 0).should eq [8, 14, 20]
    end
  end

  # #86: `textDocument/implementation` on a module or abstract type returns only
  # concrete implementing types, skipping intermediate abstract classes/structs and sub-modules.
  it "excludes intermediate abstract classes, abstract structs, and sub-modules from type implementations" do
    files = {"src/nav.cr" => <<-CR}
      module Persistable
        abstract def save : Bool
      end

      module ExtendedPersistable
        include Persistable
      end

      abstract class BaseStore
        include ExtendedPersistable
      end

      class MemoryStore < BaseStore
        def save : Bool
          true
        end
      end

      abstract struct BaseRecord
        include Persistable
      end

      struct InlineRecord < BaseRecord
        def save : Bool
          true
        end
      end

      module Unimplemented
      end

      abstract class OnlyAbstract
        include Unimplemented
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      # Module -> only concrete class & struct, skipping sub-module and abstract intermediates.
      nav_lines(c, "textDocument/implementation", "Persistable\n  abstract", 0).should eq [12, 22]
      # Intermediate abstract class -> concrete subclass only.
      nav_lines(c, "textDocument/implementation", "BaseStore\n  include", 0).should eq [12]
      # Module with only an abstract implementor -> empty.
      nav_lines(c, "textDocument/implementation", "Unimplemented\nend", 0).should be_empty
    end
  end
end

describe "type definition and declaration" do
  it "advertises typeDefinition and declaration" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      caps = c.init_result["capabilities"]
      caps["typeDefinitionProvider"].should eq true
      caps["declarationProvider"].should eq true
    end
  end

  it "goes to the type of a local, each reopening once" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      type_defs(c, "  p\nend", 2).should eq [{"app.cr", 1}]
      type_defs(c, "p = Point").should eq [{"app.cr", 1}]
    end
  end

  it "adds workspace reopenings in other files" do
    files = TYPE_DEF_APP.merge({"shard.yml" => "name: p\ntargets:\n  p:\n    main: src/main.cr\n", "src/ext.cr" => "class Point\n  def z; end\nend\n", "src/main.cr" => "require \"./app\"\nrequire \"./ext\"\n"})
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      type_defs(c, "p = Point").should eq [{"app.cr", 1}, {"ext.cr", 1}]
    end
  end

  it "lists every member of a union, Nil included" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      r = type_defs(c, "maybe = ")
      r.should contain({"app.cr", 1})
      r.map(&.[0]).should contain("object.cr") # struct Nil
      r.size.should eq 2
    end
  end

  it "goes to the generic type, not its arguments" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      type_defs(c, "names = ").map(&.[0]).should eq ["enumerable.cr"] # class Array(T)
      type_defs(c, "pair = ").should eq [{"app.cr", 17}]
    end
  end

  it "covers block arguments, ivars, tuples and call results" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      type_defs(c, "pt.x_value", 0).should eq [{"app.cr", 1}]
      type_defs(c, "    @x\n", 4).map(&.[0]).should eq ["object.cr"] # Int32
      type_defs(c, "tup = ").map(&.[0]).should eq ["enumerable.cr"]  # Tuple
      type_defs(c, "origin\n").should eq [{"app.cr", 1}]
    end
  end

  it "goes to the type itself on a constant or its metaclass" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      type_defs(c, "  Point\n  cls", 2).should eq [{"app.cr", 1}]
      type_defs(c, "cls = ").should eq [{"app.cr", 1}]
    end
  end

  it "gives nothing for unknown types" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      type_defs(c, "what = ").should be_empty
    end
  end

  it "answers declaration like definition" do
    with_client(TYPE_DEF_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      pos = c.pos("src/app.cr", "x_value }")
      d = c.request("textDocument/definition", {textDocument: {uri: u}, position: pos})
      c.request("textDocument/declaration", {textDocument: {uri: u}, position: pos}).should eq d
      d.as_a.size.should eq 1
    end
  end
end

describe "constants shadowing outer types" do
  files = {
    "src/app.cr" => <<-CR,
      class Log
        def self.for(s : String) : Log
          new
        end
        def warn; end
      end

      module Steam
        Log = ::Log.for("steam")

        def self.run
          Log.warn
          x = Log
        end

        module Inner
          def self.f
            y = Log
          end
        end
      end

      module Other
        X = 1
        module Deep
          class X; end
          def self.g
            z = X
          end
        end
      end

      top = Log
      CR
  }

  it "resolves a bare name to the innermost constant before any type" do
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      defn = ->(needle : String, shift : Int32) do
        d = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", needle, shift)})
        d.as_a.map { |x| x["range"]["start"]["line"].as_i + 1 }
      end
      defn.call("Log.warn", 0).should eq [9]
      c.hover!("src/app.cr", "Log.warn").should contain("Steam::Log")
      x = c.hover!("src/app.cr", "x = Log")
      x.should contain("x : Log")
      x.should_not contain("Log.class")
      defn.call("::Log.for", 2).should eq [1]
      defn.call("y = Log", 4).should eq [9]
      defn.call("z = X", 4).should eq [26]
      defn.call("top = Log", 6).should eq [1]
    end
  end
end

describe "typeDefinition on lazily initialized ivars" do
  # Regression coverage for #53.
  it "jumps to the assigned type instead of Nil for @svc = nil + @svc ||= Service.new" do
    files = {"src/app.cr" => <<-CR}
      class Service
        def run : String
          "ok"
        end
      end

      class LazyHolder
        def initialize
          @svc = nil
        end

        def ensure_svc
          @svc ||= Service.new
          s = @svc
          s
        end
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      td = c.request("textDocument/typeDefinition", {
        textDocument: {uri: u},
        position:     c.pos("src/app.cr", "s = @svc", 4),
      })
      lines = td.as_a.map { |x| x["range"]["start"]["line"].as_i + 1 }
      lines.should contain 1
    end
  end

  # Regression coverage for #54.
  it "jumps to Config for @config = App.config assigned in initialize" do
    files = {"src/app.cr" => <<-CR}
      struct Config
        property size : Int32 = 1
      end

      module App
        def self.config
          Config.new
        end
      end

      class CLI
        def initialize
          @config = App.config
        end

        def run
          c = @config
          c
        end
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      td = c.request("textDocument/typeDefinition", {
        textDocument: {uri: u},
        position:     c.pos("src/app.cr", "c = @config", 4),
      })
      lines = td.as_a.map { |x| x["range"]["start"]["line"].as_i + 1 }
      lines.should contain 1
    end
  end
end

describe "file-private types and constants" do
  # Regression coverage for #63.
  it "isolates same-named file-private classes across grouped spec files" do
    files = {
      "shard.yml"           => "name: demo\nversion: 0.1.0\n",
      "spec/spec_helper.cr" => "class Example\n  def from_public : Bool\n    true\n  end\nend\n",
      "spec/a_spec.cr"      => <<-CR,
        require "./spec_helper"

        private class Example
          VAL = 1

          def shared : Int32
            VAL
          end
        end
        CR
      "spec/b_spec.cr" => <<-CR,
        require "./spec_helper"

        private class Example
          VAL = "b"

          def shared : String
            VAL
          end
        end

        ex = Example.new
        s = ex.shared
        v = Example::VAL
        pub = ::Example.new.from_public
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      c.open("spec/a_spec.cr")
      u = c.open("spec/b_spec.cr")

      # Definition on `ex.shared` and `Example` stay in b_spec.cr.
      shared_defs = c.locations("textDocument/definition", "spec/b_spec.cr", "ex.shared", 3)
      shared_defs.map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["b_spec.cr:6"]

      type_defs = c.locations("textDocument/definition", "spec/b_spec.cr", "Example.new", 0)
      type_defs.map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["b_spec.cr:3"]

      # Global `::Example` resolves to the public class in spec_helper.cr.
      pub_defs = c.locations("textDocument/definition", "spec/b_spec.cr", "::Example.new", 2)
      pub_defs.map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["spec_helper.cr:1"]

      # Hover on locals and constants inside file-private Example reflect b_spec.cr's types.
      c.hover!("spec/b_spec.cr", "s = ex.shared").should contain("s : String\n")
      c.hover!("spec/b_spec.cr", "Example::VAL", 9).should contain("Example::VAL : String\n")
      c.hover!("spec/b_spec.cr", "pub = ::Example").should contain("pub : Bool\n")
    end
  end

  it "isolates top-level private constants, defs, and macros across files" do
    files = {
      "shard.yml"           => "name: demo\nversion: 0.1.0\n",
      "spec/spec_helper.cr" => <<-CR,
        def shared_fn : Bool
          true
        end
        CR
      "spec/a_spec.cr" => <<-CR,
        require "./spec_helper"

        private LIMIT = 1

        private def local_fn : Int32
          1
        end

        private macro local_mac
          1
        end

        a_const = LIMIT
        a_fn = local_fn
        a_mac = local_mac
        a_shared = shared_fn
        CR
      "spec/b_spec.cr" => <<-CR,
        require "./spec_helper"

        private LIMIT = "two"

        private def local_fn : String
          "b"
        end

        private def shared_fn : Int32
          42
        end

        private macro local_mac
          "from_b"
        end

        b_const = LIMIT
        b_global = ::LIMIT
        b_fn = local_fn
        b_shared = shared_fn
        b_mac = local_mac
        CR
      "spec/c_spec.cr" => <<-CR,
        require "./spec_helper"

        c_const = LIMIT
        c_fn = local_fn
        c_mac = local_mac
        c_shared = shared_fn
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      c.open("spec/a_spec.cr")
      c.open("spec/b_spec.cr")
      c.open("spec/c_spec.cr")

      # Top-level private constant: same-file def/hover, hidden across files and via `::`.
      c.locations("textDocument/definition", "spec/b_spec.cr", "b_const = LIMIT", 10)
        .map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["b_spec.cr:3"]
      c.hover!("spec/b_spec.cr", "b_const = LIMIT").should contain("b_const : String\n")
      c.locations("textDocument/definition", "spec/b_spec.cr", "::LIMIT", 2).should be_empty
      c.locations("textDocument/definition", "spec/c_spec.cr", "c_const = LIMIT", 10).should be_empty

      # Top-level private def: isolated per file, shadows public def in declaring file.
      c.locations("textDocument/definition", "spec/b_spec.cr", "b_fn = local_fn", 7)
        .map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["b_spec.cr:5"]
      c.hover!("spec/b_spec.cr", "b_fn = local_fn").should contain("b_fn : String\n")
      c.locations("textDocument/definition", "spec/b_spec.cr", "b_shared = shared_fn", 11)
        .map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["b_spec.cr:9"]
      c.hover!("spec/b_spec.cr", "b_shared = shared_fn").should contain("b_shared : Int32\n")

      c.locations("textDocument/definition", "spec/c_spec.cr", "c_fn = local_fn", 7).should be_empty
      c.locations("textDocument/definition", "spec/c_spec.cr", "c_shared = shared_fn", 11)
        .map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["spec_helper.cr:1"]
      c.hover!("spec/c_spec.cr", "c_shared = shared_fn").should contain("c_shared : Bool\n")

      # Top-level private macro: isolated per file in definition and expansion hover.
      c.locations("textDocument/definition", "spec/b_spec.cr", "b_mac = local_mac", 8)
        .map { |l| "#{File.basename(l.path)}:#{l.line}" }.should eq ["b_spec.cr:13"]
      c.hover!("spec/b_spec.cr", "b_mac = local_mac").should contain("b_mac : String\n")
      c.locations("textDocument/definition", "spec/c_spec.cr", "c_mac = local_mac", 8).should be_empty
    end
  end

  it "resolves namespace-private types and constants unqualified in owner and subtypes, not qualified" do
    files = {
      "shard.yml"  => "name: demo\ntargets:\n  demo:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        module Outer
          private class Secret
            def label : String
              "ok"
            end
          end

          private SECRET_CONST = 99

          def inside
            ok_s = Secret.new.label
            ok_c = SECRET_CONST
            bad_s = Outer::Secret.new
            bad_c = Outer::SECRET_CONST
          end
        end

        class User
          include Outer

          def from_sub
            sub_s = Secret.new.label
            sub_c = SECRET_CONST
            bad_sub_s = Outer::Secret.new
            bad_sub_c = Outer::SECRET_CONST
          end
        end

        ext_s = Outer::Secret.new
        ext_c = Outer::SECRET_CONST
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")

      # Unqualified inside Outer: resolves definition and hover.
      c.locations("textDocument/definition", "src/app.cr", "ok_s = Secret.new", 7)
        .map(&.line).should eq [2]
      c.hover!("src/app.cr", "ok_s = Secret").should contain("ok_s : String\n")
      c.locations("textDocument/definition", "src/app.cr", "ok_c = SECRET_CONST", 7)
        .map(&.line).should eq [8]
      c.hover!("src/app.cr", "ok_c = SECRET_CONST").should contain("ok_c : Int32\n")

      # Unqualified inside includer User: resolves definition and hover.
      c.locations("textDocument/definition", "src/app.cr", "sub_s = Secret.new", 8)
        .map(&.line).should eq [2]
      c.hover!("src/app.cr", "sub_s = Secret").should contain("sub_s : String\n")
      c.locations("textDocument/definition", "src/app.cr", "sub_c = SECRET_CONST", 8)
        .map(&.line).should eq [8]
      c.hover!("src/app.cr", "sub_c = SECRET_CONST").should contain("sub_c : Int32\n")

      # Qualified Outer::Secret and Outer::SECRET_CONST are forbidden everywhere, even inside Outer.
      c.locations("textDocument/definition", "src/app.cr", "bad_s = Outer::Secret", 15).should be_empty
      c.locations("textDocument/definition", "src/app.cr", "bad_c = Outer::SECRET_CONST", 15).should be_empty
      c.locations("textDocument/definition", "src/app.cr", "bad_sub_s = Outer::Secret", 19).should be_empty
      c.locations("textDocument/definition", "src/app.cr", "bad_sub_c = Outer::SECRET_CONST", 19).should be_empty
      c.locations("textDocument/definition", "src/app.cr", "ext_s = Outer::Secret", 15).should be_empty
      c.locations("textDocument/definition", "src/app.cr", "ext_c = Outer::SECRET_CONST", 15).should be_empty
    end
  end
end
