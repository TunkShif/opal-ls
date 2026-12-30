require "../spec_helper"
require "../support/prelude"

include Opal

private def prepare_def(cache, src, flags = Set(String).new, file = FileId.new(1))
  Syntax::Parser.with_tree(src) do |tree|
    cache.fetch(file, tree.root.named_children.first, flags)
  end
end

describe Types::PreparedBody do
  it "reuses syntax and control flow across trees without sharing solver state" do
    cache = Types::PreparedBody::Cache.new
    src = "def identity(x); x; end"
    first = prepare_def(cache, src)
    second = prepare_def(cache, src)
    second.should be(first)
    cache.hits.should eq 1

    map = Semantics::DefMap.new
    Syntax::Parser.with_tree(PRELUDE) { |tree| map.add_file(FileId.new(0), Items::Lower.lower(tree)) }
    table = Types::TypeTable.new(map)
    ctx = Types::DefContext.new(Semantics::DefMap::PROGRAM, table.unknown, [] of String)
    a = Types::Infer.new(first, ctx, table)
    b = Types::Infer.new(second, ctx, table)
    a.param_args = [table.named?("Int32").not_nil!]
    b.param_args = [table.named?("String").not_nil!]
    a.run
    b.run
    table.to_s(a.return_type).should eq "Int32"
    table.to_s(b.return_type).should eq "String"
  end

  it "shares preparation across engine views and evicts the edited file" do
    vfs = VFS.new
    state = vfs.open("file:///prepared.cr", "def id(x); x; end\ndef entry; {id(1), id(true)}; end", 1_i64)
    map = Semantics::DefMap.new
    Syntax::Parser.with_tree(PRELUDE) { |tree| map.add_file(FileId.new(10), Items::Lower.lower(tree)) }
    map.add_file(state.id, Items::Lower.lower(state.tree))
    sources = Types::Engine::SourceCache.new
    2.times do
      engine = Types::Engine.new(map, vfs, sources: sources)
      body = Types::Bodies.new(state).at(state.text.byte_index("id(1)").not_nil!.to_u32).not_nil!
      engine.table.to_s(engine.infer_body(state, body).return_type).should eq "Tuple(Int32, Bool)"
    end
    sources.prepared_bodies.misses.should eq 1
    sources.prepared_bodies.hits.should eq 3
    sources.evict_file(state.id)
    sources.prepared_bodies.size.should eq 0
  end

  it "separates shifted ranges, equal-length expansions and changed target flags" do
    cache = Types::PreparedBody::Cache.new
    src = "def f; 1; end"
    initial = prepare_def(cache, src)
    shifted = prepare_def(cache, "\n" + src)
    shifted.body.range.start.should eq 1
    prepare_def(cache, "def f; 2; end").should_not be(initial)
    flags = Set(String).new
    conditional = "def f\n{% if flag?(:linux) %}\n1\n{% else %}\n2\n{% end %}\nend"
    before = prepare_def(cache, conditional, flags)
    flags << "linux"
    after = prepare_def(cache, conditional, flags)
    after.should_not be(before)
    after.cfg.eval_block.should_not eq before.cfg.eval_block
  end

  it "evicts by file and least recent use and can disable retention" do
    cache = Types::PreparedBody::Cache.new(2)
    a = prepare_def(cache, "def a; end")
    b = prepare_def(cache, "def b; end")
    prepare_def(cache, "def a; end").should be(a)
    c = prepare_def(cache, "def c; end", file: FileId.new(2))
    cache.size.should eq 2
    prepare_def(cache, "def b; end").should_not be(b)
    cache.evict_file(FileId.new(1))
    cache.size.should eq 1
    prepare_def(cache, "def c; end", file: FileId.new(2)).should be(c)
    disabled = Types::PreparedBody::Cache.new(0)
    prepare_def(disabled, "def a; end")
    disabled.size.should eq 0
  end
end
