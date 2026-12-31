require "../spec_helper"
require "file_utils"

include Opal::Compiler

describe Opal::Compiler::Job do
  it "collects output and exit status" do
    r = Opal::Compiler::Job.new("sh", ["-c", "echo out; echo err >&2; exit 3"]).wait
    {r.exit_code, r.stdout, r.stderr}.should eq({3, "out\n", "err\n"})
    r.completed?.should be_true
    r.success?.should be_false
  end

  it "kills on timeout and on cancel" do
    r = Opal::Compiler::Job.new("sleep", ["5"], timeout: 50.milliseconds).wait
    r.timed_out.should be_true
    r.completed?.should be_false
    r.elapsed.should be < 2.seconds

    job = Opal::Compiler::Job.new("sleep", ["5"])
    spawn { sleep 20.milliseconds; job.cancel }
    r = job.wait
    r.cancelled.should be_true
    r.elapsed.should be < 2.seconds
  end

  it "reports a missing executable" do
    r = Opal::Compiler::Job.new("/nonexistent/crystal", ["--version"]).wait
    r.launch_error.should_not be_nil
    r.completed?.should be_false
  end
end

describe Exporter do
  it "embeds each root with a trailing slash" do
    source = Exporter.source(["/a", "/b/"])
    source.should contain %("/a/")
    source.should contain %("/b/")
  end
end

describe Exporter::Facts do
  it "parses methods and ivars, and marks unfinished sections" do
    text = "noise\n" \
           "opal:M\tFoo\tfalse\tpublic\t/w/a.cr:3:5\tfalse\t\"@x = x + 1\"\tbar(x : Int32) : String\n" \
           "opal:M\t\ttrue\tprivate\t/w/b.cr:1:1\ttrue\t\"\"\tbaz()\n" \
           "opal:MEND\nopal:I\tFoo\t@x\t(Int32 | Nil)\n"
    facts = Exporter::Facts.parse(text)
    ms = facts.methods.not_nil!
    ms.map { |m| {m.owner, m.class_level, m.visibility, m.file, m.line, m.column, m.header} }.should eq [
      {"Foo", false, "public", "/w/a.cr", 3, 5, "bar(x : Int32) : String"},
      {"", true, "private", "/w/b.cr", 1, 1, "baz()"},
    ]
    ms.map(&.body).should eq ["@x = x + 1", nil]
    ms.map(&.abstract).should eq [false, true]
    facts.ivars.should be_nil # no IEND: the compile stopped before typing ivars
    Exporter::Facts.parse("opal:MEND\nopal:IEND\n").ivars.should eq [] of Exporter::IvarFact
  end

  it "unescapes the body literal" do
    # Exactly what `m.body.stringify` prints for a body that holds a string
    # literal, a tab, a newline, a backslash, an interpolation and unicode.
    body = %q{"a = \"q\"\tb\nc\\d \#{x} \u00E9 \u{1F48E}"}
    line = %(opal:M\tFoo\tfalse\tpublic\t/w/a.cr:2:3\tfalse\t#{body}\tf()\nopal:MEND\n)
    Exporter::Facts.parse(line).methods.not_nil!.first.body.should eq "a = \"q\"\tb\nc\\d \#{x} é 💎"
  end

  it "drops a body that is not a literal" do
    line = %(opal:M\tFoo\tfalse\tpublic\t/w/a.cr:2:3\tfalse\tgarbage\tf()\nopal:MEND\n)
    Exporter::Facts.parse(line).methods.not_nil!.first.body.should be_nil
  end
end

describe Opal::Workspace::CompilerFacts do
  it "adds only members missing from source" do
    text = "class Foo\n  getter a : Int32\n  {% for n in %w(b) %}\n    def {{n.id}}; end\n  {% end %}\n  def c; end\nend\n"
    tree = Opal::Items::Lower.lower(Opal::Syntax::Parser.new.parse(text))
    map = Opal::Semantics::DefMap.new
    file = Opal::FileId.new(0)
    map.add_file(file, tree)
    facts = Opal::Workspace::CompilerFacts.new([
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "a() : Int32"),
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 3, 3, "b()"),
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 6, 3, "c()"),
      Exporter::MethodFact.new("Nope", false, "public", "/w/a.cr", 6, 3, "d()"),
    ], [
      Exporter::IvarFact.new("Foo", "@a", "Int32"),
      Exporter::IvarFact.new("Foo", "@z", "String"),
    ])
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 2
    foo = map[map.lookup_path("Foo").not_nil!]
    foo.members["b"].first.item.origin.compiler?.should be_true
    foo.members["b"].first.item.range.should eq Opal::TextRange.new(text.index!("{%").to_u32, text.index!("{%").to_u32 + 1)
    foo.members["a"].size.should eq 1
    foo.members["c"].size.should eq 1
    foo.members["@z"].first.item.detail.should eq "String"
  end

  it "types ivars set in the type body, not those declared or inherited" do
    text = "class Foo\n  @a : Int32\n  @b = 1..2\nend\nclass Sub < Foo\nend\nlib L\n  struct S\n    x : Int32\n  end\nend\n"
    map = Opal::Semantics::DefMap.new
    file = Opal::FileId.new(0)
    map.add_file(file, Opal::Items::Lower.lower(Opal::Syntax::Parser.new.parse(text)))
    facts = Opal::Workspace::CompilerFacts.new([] of Exporter::MethodFact, [
      Exporter::IvarFact.new("Foo", "@a", "Int32"),
      Exporter::IvarFact.new("Foo", "@b", "Range(Int32, Int32)"),
      Exporter::IvarFact.new("Sub", "@b", "Range(Int32, Int32)"),
      Exporter::IvarFact.new("L::S", "@x", "Int32"),
    ])
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 1
    foo = map[map.lookup_path("Foo").not_nil!]
    foo.members["@a"].size.should eq 1
    foo.members["@b"].map(&.item.origin).should eq [Opal::Items::Origin::Source, Opal::Items::Origin::Compiler]
    foo.members["@b"][0].item.initializer?.should be_true
    map[map.lookup_path("Sub").not_nil!].members["@b"]?.should be_nil
  end

  it "keeps overloads that share one location" do
    text = "class Foo\n  {% for t in [Int32, String] %}\n    def add(x : {{t}}); end\n  {% end %}\nend\n"
    map = Opal::Semantics::DefMap.new
    file = Opal::FileId.new(0)
    map.add_file(file, Opal::Items::Lower.lower(Opal::Syntax::Parser.new.parse(text)))
    facts = Opal::Workspace::CompilerFacts.new([
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "add(x : Int32)"),
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "add(x : String)"),
    ], [] of Exporter::IvarFact)
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 2
    adds = map[map.lookup_path("Foo").not_nil!].members["add"]
    adds.compact_map(&.item.signature.try(&.params.first.restriction)).should eq ["Int32", "String"]
  end
end

describe "Opal::Workspace::CompilerFacts.gaps" do
  it "keeps only methods that no source item gives" do
    text = <<-CR
      class Foo
        getter a : Int32
        {% for n in %w(b c) %}
          def {{n.id}}; end
        {% end %}
        def initialize(@x : Int32); end
        def self.d; end
      end
      lib L
        fun f(x : Int32) : Int32
      end
      CR
    fact = ->(owner : String, cls : Bool, line : Int32, col : Int32, header : String) do
      Exporter::MethodFact.new(owner, cls, "public", "/s/a.cr", line, col, header)
    end
    facts = [
      fact.call("Foo", false, 2, 3, "a() : Int32"),        # getter
      fact.call("Foo", false, 3, 3, "b()"),                # {% for %}
      fact.call("Foo", false, 3, 3, "c()"),                # {% for %}
      fact.call("Foo", true, 6, 3, "new(x : Int32)"),      # from initialize
      fact.call("Foo", true, 7, 3, "d()"),                 # written
      fact.call("Foo", false, 7, 3, "d()"),                # instance d: not written
      fact.call("L", true, 10, 3, "f(x : Int32) : Int32"), # lib fun
      fact.call("Foo", false, 2, 3, "z()"),                # other file: unreadable
    ]
    facts[-1] = facts[-1].copy_with(file: "/s/missing.cr")
    gaps = Opal::Workspace::CompilerFacts.gaps(facts, ->(p : String) { p == "/s/a.cr" ? text.as(String?) : nil })
    gaps.map { |f| {f.class_level, f.header} }.should eq [{false, "b()"}, {false, "c()"}, {false, "d()"}]
  end
end

describe "Opal::Workspace::CompilerFacts macro blocks and params" do
  it "treats defs inside a {% begin %} as declared at its {%" do
    text = "class File\n  {% begin %}\n    def self.open(x : Int32) : Int32\n    end\n  {% end %}\nend\n"
    facts = [Exporter::MethodFact.new("File", true, "public", "/s/f.cr", 2, 3, "open(x : Int32) : Int32")]
    Opal::Workspace::CompilerFacts.gaps(facts, ->(_p : String) { text.as(String?) }).should be_empty
    map = Opal::Semantics::DefMap.new
    file = Opal::FileId.new(0)
    map.add_file(file, Opal::Items::Lower.lower(Opal::Syntax::Parser.new.parse(text)))
    Opal::Workspace::CompilerFacts.new(facts).apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 0
  end

  it "keeps ivar types from restricted initialize params, block params too" do
    text = "class It(T, U)\n  def initialize(@p : T, &@blk : T -> U)\n  end\nend\n"
    map = Opal::Semantics::DefMap.new
    file = Opal::FileId.new(0)
    map.add_file(file, Opal::Items::Lower.lower(Opal::Syntax::Parser.new.parse(text)))
    facts = Opal::Workspace::CompilerFacts.new([] of Exporter::MethodFact, [
      Exporter::IvarFact.new("It", "@p", "T"),
      Exporter::IvarFact.new("It", "@blk", "Proc(T, U)"),
    ])
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 0
  end
end

describe "Exporter.stdlib_program" do
  it "requires every top-level stdlib file except those that don't compile alone" do
    dir = File.tempname("opal-stdlib")
    Dir.mkdir_p(File.join(dir, "json"))
    {"prelude", "json", "llvm", "empty", "docs_main", "xml"}.each { |n| File.write(File.join(dir, "#{n}.cr"), "") }
    Exporter.stdlib_files(dir).should eq ["json", "xml"]
    src = Exporter.stdlib_program(dir)
    src.should start_with %(require "json"\nrequire "xml"\n)
    src.should contain %(__opal_roots = [""])
    Exporter.stdlib_program(dir, prelude_only: true).should_not contain %(require ")
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end

describe "Opal::Workspace::CompilerFacts digests" do
  it "skips files changed since the facts were taken" do
    text = "class Foo\n  {% for n in %w(b) %}\n    def {{n.id}}; end\n  {% end %}\nend\n"
    map = Opal::Semantics::DefMap.new
    file = Opal::FileId.new(0)
    map.add_file(file, Opal::Items::Lower.lower(Opal::Syntax::Parser.new.parse(text)))
    m = [Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "b()")]
    stale = Opal::Workspace::CompilerFacts.new(m, [] of Exporter::IvarFact, {"/w/a.cr" => Opal::StableHash.hash("old")})
    stale.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 0
    fresh = Opal::Workspace::CompilerFacts.new(m, [] of Exporter::IvarFact, {"/w/a.cr" => Opal::StableHash.hash(text)})
    fresh.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 1
  end
end
