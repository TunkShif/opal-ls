require "../spec_helper"
require "file_utils"

include Opal
include Opal::Workspace

private def with_project(files : Hash(String, String), &)
  root = File.tempname("opal-ws")
  files.each do |path, text|
    full = File.join(root, path)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

private def project(root : String) : Project
  # No stdlib: keeps specs fast and independent of the installed compiler.
  Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
end

describe RequireResolver do
  it "resolves like the compiler's CrystalPath" do
    with_project({
      "src/app.cr"                   => "",
      "src/app/models/user.cr"       => "",
      "src/app/models/nested/x.cr"   => "",
      "src/helper.cr"                => "",
      "src/dir/dir.cr"               => "",
      "lib/kemal/src/kemal.cr"       => "",
      "lib/kemal/src/kemal/route.cr" => "",
      "lib/db/src/db/pool.cr"        => "",
    }) do |root|
      r = RequireResolver.new([File.join(root, "lib")])
      from = File.join(root, "src/app.cr")
      r.resolve("./helper", from).should eq [File.join(root, "src/helper.cr")]
      r.resolve("./helper.cr", from).should eq [File.join(root, "src/helper.cr")]
      r.resolve("./dir", from).should eq [File.join(root, "src/dir/dir.cr")]
      r.resolve("./app/models/*", from).should eq [File.join(root, "src/app/models/user.cr")]
      r.resolve("./app/models/**", from).should eq [
        File.join(root, "src/app/models/user.cr"), File.join(root, "src/app/models/nested/x.cr"),
      ]
      r.resolve("kemal", from).should eq [File.join(root, "lib/kemal/src/kemal.cr")]
      r.resolve("kemal/route", from).should eq [File.join(root, "lib/kemal/src/kemal/route.cr")]
      r.resolve("db/pool", from).should eq [File.join(root, "lib/db/src/db/pool.cr")]
      r.resolve("missing", from).should be_empty
      r.resolve("./missing", from).should be_empty
    end
  end

  it "resolves unsaved open buffers as files" do
    with_project({
      "src/app.cr"   => "",
      "src/dir/a.cr" => "",
    }) do |root|
      r = RequireResolver.new([File.join(root, "lib")])
      from = File.join(root, "src/app.cr")
      extra = File.join(root, "src/extra.cr")
      r.resolve("./extra", from).should be_empty
      r.unsaved = Set{extra}
      r.resolve("./extra", from).should eq [extra]
      # A glob finds an unsaved buffer in an existing directory.
      b = File.join(root, "src/dir/b.cr")
      r.unsaved = Set{extra, b}
      r.resolve("./dir/*", from).should eq [File.join(root, "src/dir/a.cr"), b]
    end
  end
end

describe Index do
  it "preserves word hashes through suffixes, non-ASCII and broken input" do
    inputs = ["", "1abc?=a=Z__9! _x_9 xyz!!", "éfoo?😀𐍈bar1=あ_A", "x\0y", String.new(Bytes[97, 255, 98]),
              String.new(Bytes.new(256) { |i| i.to_u8 }), File.read(__FILE__)]
    inputs.each do |text|
      expected = Set(UInt64).new
      text.scrub.scan(/[A-Za-z_][A-Za-z0-9_]*[?!=]?/) { |m| expected << StableHash.hash(m[0]) }
      Index.words(text).should eq expected
    end
  end

  it "indexes workspace files and their require closure" do
    with_project({
      "shard.yml"                => "name: app",
      "src/app.cr"               => %(require "dep"\nrequire "./app/*"\nmodule App; end),
      "src/app/user.cr"          => "class App::User < Dep::Base; end",
      "lib/dep/src/dep.cr"       => "module Dep\n  class Base\n    def save; end\n  end\nend",
      "lib/unused/src/unused.cr" => "class Unused; end",
    }) do |root|
      idx = Index.new(project(root), VFS.new)
      idx.load(workers: 1)
      map = idx.def_map
      user = map.lookup_path("App::User").not_nil!
      map.lookup_member(user, "save").size.should eq 1
      # Unrequired shards are not indexed.
      map.lookup_path("Unused").should be_nil
    end
  end

  it "loads in parallel with the same result" do
    files = {"src/a.cr" => %(require "./b/*")}
    20.times { |i| files["src/b/f#{i}.cr"] = "class C#{i}\n  def m#{i}; end\nend" }
    with_project(files) do |root|
      seq = Index.new(project(root), VFS.new).tap(&.load(workers: 1))
      par = Index.new(project(root), VFS.new).tap(&.load(workers: 4))
      par.size.should eq seq.size
      par.def_map.types.map(&.full_name).sort.should eq seq.def_map.types.map(&.full_name).sort
    end
  end

  it "does not rebuild the DefMap for body-only edits" do
    with_project({
      "shard.yml" => "name: demo\n",
      "src/a.cr"  => "class A\n  def foo\n    1\n  end\nend\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      idx.def_map
      rebuilds = idx.rebuilds

      uri = VFS.uri_for(File.join(root, "src/a.cr"))
      state = vfs.open(uri, File.read(File.join(root, "src/a.cr")), 1)
      idx.update(state).should be_false
      body_edit = vfs.change(uri, 2, [{LineCol.new(2, 4), LineCol.new(2, 5), "x + 2"}], PositionEncoding::UTF16)
      idx.update(body_edit).should be_false
      idx.def_map
      idx.rebuilds.should eq rebuilds

      decl_edit = vfs.change(uri, 3, [{LineCol.new(0, 6), LineCol.new(0, 7), "B"}], PositionEncoding::UTF16)
      idx.update(decl_edit).should be_true
      idx.def_map
      idx.rebuilds.should eq rebuilds + 1
    end
  end

  it "picks up new requires from edited files" do
    with_project({"src/a.cr" => "", "src/b.cr" => "class FromB; end"}) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      size = idx.size
      uri = VFS.uri_for(File.join(root, "src/a.cr"))
      state = vfs.open(uri, %(require "./b"), 1)
      idx.update(state).should be_true
      idx.size.should eq size
      # No shard.yml: a.cr is a loose file and sees what it requires.
      idx.def_map_for(state.id).lookup_path("FromB").should_not be_nil
    end
  end

  it "sorts spec view roots by path when FileIds were assigned in another order" do
    with_project({
      "shard.yml"           => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"          => "class App\nend\n",
      "spec/spec_helper.cr" => "module SpecHelper\nend\n",
      "spec/z_spec.cr"      => "require \"./spec_helper\"\n",
      "spec/a_spec.cr"      => "require \"./spec_helper\"\n",
    }) do |root|
      vfs = VFS.new
      z_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/z_spec.cr")))
      a_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/a_spec.cr")))
      z_id.value.should be < a_id.value
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      roots = idx.view_for(a_id).roots
      names = roots.map { |id| File.basename(idx.entry?(id).not_nil!.path) }
      names.should eq ["a_spec.cr", "z_spec.cr"]
    end
  end

  it "drops a file required only inside a false reflection branch and keeps a macro require" do
    with_project({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        {% if @top_level.class? %}
          require "./ghost"
        {% end %}
        require "./kept"
        macro pull
          require "./dyn"
        end
        pull
        CR
      "src/ghost.cr" => "class Ghost\nend\n",
      "src/kept.cr"  => "class Kept\nend\n",
      "src/dyn.cr"   => "class Dyn\nend\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      app = vfs.id_for(VFS.uri_for(File.join(root, "src/app.cr")))
      idx.entry_for_path?(File.join(root, "src/ghost.cr")).should_not be_nil
      map = idx.def_map_for(app)
      map.lookup_path("Ghost").should be_nil
      map.lookup_path("Kept").should_not be_nil
      map.lookup_path("Dyn").should_not be_nil
      names = idx.visible_files(app).map { |id| File.basename(idx.entry?(id).not_nil!.path) }
      names.includes?("app.cr").should be_true
      names.includes?("kept.cr").should be_true
      names.includes?("dyn.cr").should be_true
      names.includes?("ghost.cr").should be_false
    end
  end

  it "resolves false-branch and macro-only files on their first lookup" do
    with_project({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        class App; end
        {% if @top_level.class? %}
          require "./ghost"
        {% end %}
        macro pull
          require "./dyn"
        end
        pull
        CR
      "src/ghost.cr" => "class Ghost; end",
      "src/dyn.cr"   => "class Dyn; end",
    }) do |root|
      vfs = VFS.new
      ghost = vfs.id_for(VFS.uri_for(File.join(root, "src/ghost.cr")))
      dyn = vfs.id_for(VFS.uri_for(File.join(root, "src/dyn.cr")))
      app = vfs.id_for(VFS.uri_for(File.join(root, "src/app.cr")))

      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      idx.rebuilds.should eq 0
      first = idx.def_map_for(ghost)
      first.lookup_path("Ghost").should_not be_nil
      first.lookup_path("App").should be_nil
      idx.def_map_for(ghost).should be first
      idx.visible_files(ghost).should eq Set{ghost}

      cold = Index.new(project(root), vfs).tap(&.load(workers: 1))
      cold.visible_files(dyn).should eq Set{app, dyn}
      cold.def_map_for(dyn).should be cold.def_map
      cold.rebuilds.should eq 1

      cold = Index.new(project(root), vfs).tap(&.load(workers: 1))
      cold.visible_files(ghost).should eq Set{ghost}
      cold.rebuilds.should eq 1 # Resolving project membership does not build the standalone map.
    end
  end

  it "refreshes cross-file macro spans in live maps and across cache hits" do
    definition = "macro gen\n  def emitted; end\nend\n"
    caller = "require \"./macros\"\ngen\n"
    with_project({
      "shard.yml"     => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"    => caller,
      "src/macros.cr" => definition,
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      macro_uri = VFS.uri_for(File.join(root, "src/macros.cr"))
      macro_file = vfs.id_for(macro_uri)
      call_uri = VFS.uri_for(File.join(root, "src/app.cr"))
      call_file = vfs.id_for(call_uri)
      segments = ->(map : Semantics::DefMap) do
        map.expansions.for_file(call_file).find! { |exp| exp.macro_name == "gen" }.span_map.segments
          .select(&.kind.macro_def?).map do |seg|
          seg.file.should eq macro_file
          TextRange.new(seg.src_start, seg.src_end)
        end
      end

      map = idx.def_map
      map.expansions.for_file(macro_file).should be_empty
      original = segments.call(map)
      original.should_not be_empty
      padding = "# moved\n\n"
      idx.update(vfs.open(macro_uri, padding + definition, 1)).should be_false
      idx.def_map.should be map
      shifted = original.map { |r| TextRange.new(r.start + padding.bytesize.to_u32, r.end + padding.bytesize.to_u32) }
      segments.call(map).should eq shifted

      # Change declarations after the call without moving its range.
      hits = idx.expansion_cache.hits
      idx.update(vfs.open(call_uri, caller + "class Added; end\n", 1)).should be_true
      segments.call(idx.def_map).should eq shifted
      idx.expansion_cache.hits.should eq hits
      idx.update(vfs.open(call_uri, caller + "class Replaced; end\n", 2)).should be_true
      segments.call(idx.def_map).should eq shifted
      idx.expansion_cache.hits.should eq hits + 1
    end
  end
end

describe "DefIds and the word index" do
  it "names items by index path and finds files by word" do
    with_project({
      "shard.yml" => "name: x\ntargets:\n  x:\n    main: src/a.cr\n",
      "src/a.cr"  => "require \"./b\"\nclass A\n  def foo; end\n  def foo(x); end\nend\nA.new.foo\n",
      "src/b.cr"  => "class B\n  def bar?; end\nend\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      map = idx.def_map
      a = map.lookup_path("A").not_nil!
      sites = map[a].members["foo"]
      ids = sites.map { |s| idx.def_id(s).not_nil! }
      ids.map(&.path).should eq [[0, 0], [0, 1]] # overloads are distinct
      idx.item(ids[1]).not_nil!.same?(sites[1].item).should be_true

      a_id = vfs.id_for(VFS.uri_for(File.join(root, "src/a.cr")))
      b_id = vfs.id_for(VFS.uri_for(File.join(root, "src/b.cr")))
      idx.files_with_word("foo").should eq [a_id]
      idx.files_with_word("bar?").should eq [b_id]
      idx.files_with_word("B").should eq [b_id]

      # A body edit keeps the ids; an edit adding a word updates the index.
      uri = VFS.uri_for(File.join(root, "src/a.cr"))
      state = vfs.open(uri, File.read(File.join(root, "src/a.cr")) + "B.new.bar?\n", 1)
      idx.update(state).should be_false
      idx.def_id(sites[1]).should eq ids[1]
      idx.files_with_word("bar?").sort_by(&.value).should eq [a_id, b_id].sort_by(&.value)
    end
  end

  it "evicts idle non-project views with an LRU while keeping the project view pinned" do
    with_project({
      "shard.yml"  => "name: x\ntargets:\n  x:\n    main: src/app.cr\n",
      "src/app.cr" => "class App; end\n",
      "tool1.cr"   => "class T1; end\n",
      "tool2.cr"   => "class T2; end\n",
      "tool3.cr"   => "class T3; end\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      idx.max_non_project_views = 2

      proj_map = idx.def_map
      t1 = vfs.id_for(VFS.uri_for(File.join(root, "tool1.cr")))
      t2 = vfs.id_for(VFS.uri_for(File.join(root, "tool2.cr")))
      t3 = vfs.id_for(VFS.uri_for(File.join(root, "tool3.cr")))

      m1 = idx.def_map_for(t1)
      m2 = idx.def_map_for(t2)
      # Touch t1 so t2 becomes least recently used when t3 is built.
      idx.def_map_for(t1).should be(m1)
      m3 = idx.def_map_for(t3)

      idx.live_map?(proj_map).should be_true
      idx.live_map?(m1).should be_true
      idx.live_map?(m3).should be_true
      idx.live_map?(m2).should be_false
      idx.built_def_map_for?(t2).should be_nil
      idx.built_def_map_for?(t1).should be(m1)
      idx.view_stats.should eq({"project" => 1, "file" => 2})

      # Re-requesting an evicted view rebuilds its DefMap cleanly.
      m2_rebuilt = idx.def_map_for(t2)
      m2_rebuilt.should_not be(m2)
      m2_rebuilt.lookup_path("T2").should_not be_nil
      idx.live_map?(proj_map).should be_true

      # Open buffers keep their overlays independently of semantic residency.
      t1_uri = VFS.uri_for(File.join(root, "tool1.cr"))
      t2_uri = VFS.uri_for(File.join(root, "tool2.cr"))
      t3_uri = VFS.uri_for(File.join(root, "tool3.cr"))
      vfs.open(t1_uri, File.read(File.join(root, "tool1.cr")), 1)
      vfs.open(t2_uri, File.read(File.join(root, "tool2.cr")), 1)
      vfs.open(t3_uri, File.read(File.join(root, "tool3.cr")), 1)
      m1_open = idx.def_map_for(t1)
      m2_open = idx.def_map_for(t2)
      m3_open = idx.def_map_for(t3)
      idx.live_map?(m1_open).should be_false
      vfs.open?(t1_uri).should be_true
      idx.live_map?(m2_open).should be_true
      idx.live_map?(m3_open).should be_true
      vfs.close(t1_uri, reload: false)
      idx.evict_idle_views
      idx.live_map?(m1_open).should be_false
      idx.live_map?(m2_open).should be_true
      idx.live_map?(m3_open).should be_true
    end
  end

  it "updates plain defs in place across single and multi-view projects" do
    shared_src = <<-CR
      class Service
        def ping : Int32
          1
        end
      end
      CR
    app_src = "require \"./shared\"\n"
    spec_src = "require \"../src/app\"\nclass SpecOnly; end\n"

    with_project({
      "shard.yml"        => "name: multi\ntargets:\n  multi:\n    main: src/app.cr\n",
      "src/shared.cr"    => shared_src,
      "src/app.cr"       => app_src,
      "spec/app_spec.cr" => spec_src,
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)

      shared_uri = VFS.uri_for(File.join(root, "src/shared.cr"))
      spec_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/app_spec.cr")))
      vfs.open(shared_uri, shared_src, 1)

      proj_map = idx.def_map
      spec_map = idx.def_map_for(spec_id)
      rebuilds = idx.rebuilds
      rebuilds.should eq 2

      proj_svc = proj_map.lookup_path("Service").not_nil!
      old_ping_id = proj_map[proj_svc].members["ping"].first.item.object_id

      edited = <<-CR
        class Service
          def ping : String
            "p"
          end

          def pong : Bool
            true
          end
        end
        CR
      changed, changes = idx.update_with_changes(vfs.change(shared_uri, 2, [{nil, nil, edited}], PositionEncoding::UTF16))
      changed.should be_false
      idx.rebuilds.should eq rebuilds
      idx.def_map.should be proj_map
      idx.def_map_for(spec_id).should be spec_map

      dc = changes.not_nil!
      dc.changed_names.should eq Set{"ping", "pong"}
      dc.removed_items.should eq [old_ping_id]

      [proj_map, spec_map].each do |m|
        svc = m.lookup_path("Service").not_nil!
        m[svc].members["ping"].first.item.signature.not_nil!.return_type.should eq "String"
        m[svc].members["pong"].size.should eq 1
      end
    end
  end

  it "is fail-closed and atomic across views when a second view rejects an in-place def edit" do
    shared_src = <<-CR
      class Target
        def alpha : Int32
          1
        end
      end
      CR
    app_src = "require \"./shared\"\n"
    spec_src = <<-CR
      class Target
        macro method_added(m)
          def tracked_{{m.name.id}}; end
        end
      end
      require "../src/app"
      CR

    with_project({
      "shard.yml"        => "name: atomic\ntargets:\n  atomic:\n    main: src/app.cr\n",
      "src/shared.cr"    => shared_src,
      "src/app.cr"       => app_src,
      "spec/app_spec.cr" => spec_src,
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)

      shared_uri = VFS.uri_for(File.join(root, "src/shared.cr"))
      shared_id = vfs.id_for(shared_uri)
      spec_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/app_spec.cr")))
      vfs.open(shared_uri, shared_src, 1)

      proj_map = idx.def_map
      spec_map = idx.def_map_for(spec_id)
      rebuilds = idx.rebuilds
      proj_target = proj_map.lookup_path("Target").not_nil!
      old_entry = idx.entry?(shared_id).not_nil!

      edited = <<-CR
        class Target
          def alpha : Int32
            1
          end

          def beta : Int32
            2
          end
        end
        CR
      changed, changes = idx.update_with_changes(vfs.change(shared_uri, 2, [{nil, nil, edited}], PositionEncoding::UTF16))
      changed.should be_true
      changes.should be_nil

      # Before rebuild, neither old.items nor the accepting first view was partially mutated.
      proj_map[proj_target].members["beta"]?.should be_nil
      old_entry.items.items.first.children.map(&.name).should eq ["alpha"]

      rebuilt_proj = idx.def_map
      rebuilt_spec = idx.def_map_for(spec_id)
      rebuilt_proj.should_not be proj_map
      rebuilt_spec.should_not be spec_map
      idx.rebuilds.should eq rebuilds + 2

      rebuilt_proj[rebuilt_proj.lookup_path("Target").not_nil!].members["beta"].size.should eq 1
      sp_target = rebuilt_spec.lookup_path("Target").not_nil!
      rebuilt_spec[sp_target].members["beta"].size.should eq 1
      rebuilt_spec[sp_target].members["tracked_beta"].size.should eq 1
    end
  end

  it "classifies edit and invalidation reasons with early-cutoff rejection details" do
    # Regression coverage for #95 (observability for #94).
    app_src = <<-CR
      macro wrap(&block)
        {{ yield }}
      end

      macro make_flag(name)
        def {{ name.id }}? : Bool
          true
        end
      end

      class Demo
        def plain : Int32
          1
        end

        wrap do
          def wrapped : Int32
            2
          end
        end
      end

      make_flag :ready
      CR
    with_project({
      "shard.yml"    => "name: reason_demo\nversion: 0.1.0\ntargets:\n  reason_demo:\n    main: src/app.cr\n",
      "src/app.cr"   => app_src,
      "src/other.cr" => "class Other; end\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)

      idx.update_reason_counts["invalidate_initial_load"].should eq 1_i64
      idx.reset_perf_telemetry
      idx.update_reason_counts.should be_empty
      idx.recent_invalidations.should be_empty

      app_uri = VFS.uri_for(File.join(root, "src/app.cr"))
      v = 1_i64
      # Opening with identical text is Unchanged.
      state = vfs.open(app_uri, app_src, v)
      idx.update(state).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::Unchanged

      # Editing a declaration before any DefMap is built reports RebuildNoLiveMap.
      v += 1
      idx.update(vfs.change(app_uri, v, [{nil, nil, app_src + "\nclass PreBuild; end\n"}], PositionEncoding::UTF16)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildNoLiveMap

      # Reset back to base and build a live DefMap.
      v += 1
      idx.update(vfs.change(app_uri, v, [{nil, nil, app_src}], PositionEncoding::UTF16)).should be_true
      idx.def_map
      idx.reset_perf_telemetry

      # Shifting positions inside a method body is PositionsOnly.
      v += 1
      shifted = app_src.sub("    1\n", "    1 + 2\n")
      idx.update(vfs.change(app_uri, v, [{nil, nil, shifted}], PositionEncoding::UTF16)).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::PositionsOnly

      # Trailing EOL dot before a macro call hits DanglingCutoff.
      v += 1
      dangling = shifted.sub("make_flag :ready", "x = Demo.new.\nmake_flag :ready")
      idx.update(vfs.change(app_uri, v, [{nil, nil, dangling}], PositionEncoding::UTF16)).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::DanglingCutoff

      # Restore shifted before next edits.
      v += 1
      idx.update(vfs.change(app_uri, v, [{nil, nil, shifted}], PositionEncoding::UTF16)).should be_false

      # Adding a plain def hits EarlyCutoffPlainDef.
      v += 1
      with_plain = shifted.sub("  def plain : Int32", "  def added : Int32\n    0\n  end\n\n  def plain : Int32")
      idx.update(vfs.change(app_uri, v, [{nil, nil, with_plain}], PositionEncoding::UTF16)).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::EarlyCutoffPlainDef

      # Editing inside a macro call block body hits EarlyCutoffInPlace.
      v += 1
      in_wrap = with_plain.sub("      2\n", "      2 + 3\n")
      idx.update(vfs.change(app_uri, v, [{nil, nil, in_wrap}], PositionEncoding::UTF16)).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::EarlyCutoffInPlace

      # Adding a doc comment directly above a macro call rejects with MacroCallDocChanged.
      v += 1
      with_doc = in_wrap.sub("make_flag :ready", "# doc comment\nmake_flag :ready")
      idx.update(vfs.change(app_uri, v, [{nil, nil, with_doc}], PositionEncoding::UTF16)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildMacroCallChanged
      idx.last_update_detail.should eq "macro_call_doc_changed"
      idx.def_map

      # Swallowing a macro call via trailing assignment rejects with MacroCallMissing.
      v += 1
      swallowed = with_doc.sub("# doc comment\nmake_flag :ready", "x =\nmake_flag :ready")
      idx.update(vfs.change(app_uri, v, [{nil, nil, swallowed}], PositionEncoding::UTF16)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildMacroCallChanged
      idx.last_update_detail.should eq "macro_call_missing"
      idx.def_map

      # Adding a new class rejects with RebuildDeclChanged.
      v += 1
      idx.update(vfs.change(app_uri, v, [{nil, nil, swallowed + "\nclass Added; end\n"}], PositionEncoding::UTF16)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildDeclChanged
      idx.last_update_detail.should eq "decl_changed"
      idx.def_map

      # Adding a require reports RebuildRequiresChanged.
      v += 1
      idx.update(vfs.change(app_uri, v, [{nil, nil, %(require "./other"\n) + swallowed}], PositionEncoding::UTF16)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildRequiresChanged
      idx.def_map

      # Opening a brand-new file reports RebuildNewEntry.
      fresh_uri = VFS.uri_for(File.join(root, "src/brand_new.cr"))
      idx.update(vfs.open(fresh_uri, "class BrandNew; end\n", 1)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildNewEntry

      # Recent invalidations only contain rebuild events, with relative paths.
      events = idx.recent_invalidations
      events.should_not be_empty
      events.all?(&.reason.rebuild?).should be_true
      events.any? { |e| e.file == "src/app.cr" && e.reason.rebuild_macro_call_changed? && e.detail == "macro_call_doc_changed" }.should be_true
      events.any? { |e| e.file == "src/app.cr" && e.reason.rebuild_macro_call_changed? && e.detail == "macro_call_missing" }.should be_true
      events.any? { |e| e.file == "src/brand_new.cr" && e.reason.rebuild_new_entry? }.should be_true
    end
  end

  it "classifies def-guard and reflected-body rebuilds and bounds the invalidation ring" do
    src = <<-CR
      class Hooked
        macro method_added(method)
        end

        def alpha : Int32
          1
        end
      end

      class Reflected
        def body_fn : Int32
          10
        end

        {% for m in @type.methods %}
          def reflected_{{ m.name.id }} : Int32
            {{ m.body }}
          end
        {% end %}
      end
      CR
    with_project({
      "shard.yml"  => "name: guard_demo\nversion: 0.1.0\ntargets:\n  guard_demo:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      idx.def_map
      idx.reset_perf_telemetry

      uri = VFS.uri_for(File.join(root, "src/app.cr"))
      vfs.open(uri, src, 1)

      # Adding a plain def inside a class with `method_added` hits RebuildDefGuard.
      with_beta = src.sub("  def alpha : Int32", "  def beta : Int32\n    2\n  end\n\n  def alpha : Int32")
      idx.update(vfs.change(uri, 2, [{nil, nil, with_beta}], PositionEncoding::UTF16)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildDefGuard
      idx.last_update_detail.should eq "method_added_hook"
      idx.def_map

      # Editing a reflected def's body hits RebuildReflectedBody.
      edited_body = with_beta.sub("    10\n", "    20\n")
      idx.update(vfs.change(uri, 3, [{nil, nil, edited_body}], PositionEncoding::UTF16)).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildReflectedBody
      idx.def_map

      # Ring buffer stays bounded at MAX_INVALIDATION_EVENTS.
      (Index::MAX_INVALIDATION_EVENTS + 8).times do |i|
        idx.update(vfs.change(uri, (4 + i).to_i64, [{nil, nil, edited_body + "\nclass C#{i}; end\n"}], PositionEncoding::UTF16)).should be_true
        idx.def_map
      end
      idx.recent_invalidations.size.should eq Index::MAX_INVALIDATION_EVENTS
    end
  end

  it "delegates file loading, commits, and flushes through a custom CacheAdapter" do
    with_project({
      "shard.yml"  => "name: adapter_demo\ntargets:\n  adapter_demo:\n    main: src/app.cr\n",
      "src/app.cr" => "class FromDisk; end\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      adapter = MemoryCacheAdapter.new
      idx.cache_adapter = adapter

      idx.load(workers: 1)
      idx.parsed.should eq 1
      adapter.commits.should eq 1
      adapter.flushes.should eq 1
      idx.def_map.lookup_path("FromDisk").should_not be_nil

      # Second index sharing the in-memory adapter hits cache without parsing.
      idx2 = Index.new(project(root), VFS.new)
      idx2.cache_adapter = adapter
      idx2.load(workers: 1)
      idx2.parsed.should eq 0
      idx2.def_map.lookup_path("FromDisk").should_not be_nil
      idx2.flush_expansion_cache
      adapter.expansion_flushes.should eq 1
    end
  end

  it "keeps DefMap live across body edits in record ... do ... end and spec describe blocks (#97)" do
    stdlib_obj = <<-'CR'
      class Object
        macro getter(*names)
          {% for name in names %}
            def {{ name.var.id }} : {{ name.type }}
              @{{ name.var.id }}
            end
          {% end %}
        end
      end

      macro record(name, *properties)
        struct {{ name.id }}
          {% for prop in properties %}
            getter {{ prop }}
          {% end %}
          def initialize({{ *properties.map { |p| "@#{p.var.id} : #{p.type}".id } }})
          end
          {{ yield }}
        end
      end
      CR
    app_src = <<-CR
      record Pair, a : Int32, b : Int32 do
        def total : Int32
          @a + @b
        end
      end
      CR
    spec_src = <<-CR
      require "../src/app"
      describe Pair do
        it "adds" do
          Pair.new(1, 2).total
        end
      end
      CR
    with_project({
      "shard.yml"          => "name: rec_demo\ntargets:\n  rec_demo:\n    main: src/app.cr\n",
      ".stdlib/prelude.cr" => "require \"./object\"\n",
      ".stdlib/object.cr"  => stdlib_obj,
      "src/app.cr"         => app_src,
      "spec/app_spec.cr"   => spec_src,
    }) do |root|
      std_dir = File.join(root, ".stdlib")
      proj = Project.new(root, [std_dir], std_dir, "1.22.2", "x86_64-unknown-linux-gnu")
      vfs = VFS.new
      idx = Index.new(proj, vfs).tap(&.load(workers: 1))

      app_uri = VFS.uri_for(File.join(root, "src/app.cr"))
      spec_uri = VFS.uri_for(File.join(root, "spec/app_spec.cr"))
      spec_id = vfs.id_for(spec_uri)
      vfs.open(app_uri, app_src, 1)
      vfs.open(spec_uri, spec_src, 1)

      proj_map = idx.def_map
      spec_map = idx.def_map_for(spec_id)
      rebuilds = idx.rebuilds

      # Body edit inside `record ... do ... end` hits EarlyCutoffInPlace across both views.
      edited_app = app_src.sub("@a + @b", "@a + @b + 10")
      idx.update(vfs.change(app_uri, 2, [{nil, nil, edited_app}], PositionEncoding::UTF16)).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::EarlyCutoffInPlace
      idx.rebuilds.should eq rebuilds
      idx.def_map.should be proj_map
      idx.def_map_for(spec_id).should be spec_map

      # Edit inside non-macro `describe` block in spec hits EarlyCutoffInPlace without rebuilding.
      edited_spec = spec_src.sub("Pair.new(1, 2).total", "Pair.new(3, 4).total")
      idx.update(vfs.change(spec_uri, 2, [{nil, nil, edited_spec}], PositionEncoding::UTF16)).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::EarlyCutoffInPlace
      idx.rebuilds.should eq rebuilds
      idx.def_map_for(spec_id).should be spec_map
    end
  end

  it "invalidates only affected views via reverse dependencies (#108, #98)" do
    with_project({
      "shard.yml"           => "name: iso\ntargets:\n  iso:\n    main: src/app.cr\n",
      "src/app.cr"          => "class App\nend\n",
      "spec/spec_helper.cr" => "require \"../src/app\"\n",
      "spec/app_spec.cr"    => "require \"./spec_helper\"\nclass SpecOne\nend\n",
      "scripts/tool.cr"     => "class ToolOnly\nend\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))

      app_uri = VFS.uri_for(File.join(root, "src/app.cr"))
      spec_uri = VFS.uri_for(File.join(root, "spec/app_spec.cr"))
      tool_uri = VFS.uri_for(File.join(root, "scripts/tool.cr"))
      spec_id = vfs.id_for(spec_uri)
      tool_id = vfs.id_for(tool_uri)

      proj_map = idx.def_map
      spec_map = idx.def_map_for(spec_id)
      tool_map = idx.def_map_for(tool_id)

      # Declaration edit in `spec/app_spec.cr` invalidates ONLY the spec view.
      vfs.open(spec_uri, File.read(File.join(root, "spec/app_spec.cr")), 1)
      idx.update(vfs.change(spec_uri, 2, [{nil, nil, "require \"./spec_helper\"\nclass SpecOne; end\nclass SpecTwo; end\n"}], PositionEncoding::UTF16)).should be_true
      idx.live_map?(spec_map).should be_false
      idx.live_map?(proj_map).should be_true
      idx.live_map?(tool_map).should be_true
      spec_map2 = idx.def_map_for(spec_id)
      spec_map2.lookup_path("SpecTwo").should_not be_nil

      # Declaration edit in `src/app.cr` invalidates project + spec views, keeping `tool.cr` live.
      vfs.open(app_uri, File.read(File.join(root, "src/app.cr")), 1)
      idx.update(vfs.change(app_uri, 2, [{nil, nil, "class App; end\nclass AppTwo; end\n"}], PositionEncoding::UTF16)).should be_true
      idx.live_map?(proj_map).should be_false
      idx.live_map?(spec_map2).should be_false
      idx.live_map?(tool_map).should be_true
      idx.def_map.lookup_path("AppTwo").should_not be_nil
      idx.def_map_for(tool_id).should be(tool_map)
    end
  end

  it "isolates newly opened nested monorepo disk files without rebuilding the project view (#98)" do
    with_project({
      "shard.yml"                          => "name: mono\ntargets:\n  mono:\n    main: src/mono.cr\n",
      "src/mono.cr"                        => "class Mono; end\n",
      "components/sub/shard.yml"           => "name: sub\n",
      "components/sub/src/sub.cr"          => "class Sub; end\n",
      "components/sub/spec/spec_helper.cr" => "require \"../src/sub\"\n",
      "components/sub/spec/a_spec.cr"      => "require \"./spec_helper\"\nclass SubSpecA; end\n",
      "components/sub/spec/b_spec.cr"      => "require \"./spec_helper\"\nclass SubSpecB; end\n",
      "spec/spec_helper.cr"                => "require \"../src/mono\"\n",
      "spec/one_spec.cr"                   => "require \"./spec_helper\"\nclass One; end\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      proj_map = idx.def_map
      spec_one_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/one_spec.cr")))
      spec_map = idx.def_map_for(spec_one_id)
      rebuilds = idx.rebuilds

      # Nested component file was not indexed at root load; opening it from disk is isolated.
      sub_path = File.join(root, "components/sub/src/sub.cr")
      sub_uri = VFS.uri_for(sub_path)
      idx.entry_for_path?(sub_path).should be_nil
      sub_state = vfs.open(sub_uri, File.read(sub_path), 1)
      idx.update(sub_state).should be_false
      idx.last_update_reason.should eq Index::UpdateReason::NewEntryIsolated
      idx.live_map?(proj_map).should be_true
      idx.live_map?(spec_map).should be_true
      idx.rebuilds.should eq rebuilds

      # Opening a nested component spec indexes its sibling specs on first view build,
      # so opening subsequent specs in the same component stays unchanged with zero rebuilds.
      sub_a_path = File.join(root, "components/sub/spec/a_spec.cr")
      sub_b_path = File.join(root, "components/sub/spec/b_spec.cr")
      sub_a_state = vfs.open(VFS.uri_for(sub_a_path), File.read(sub_a_path), 1)
      idx.update(sub_a_state).should be_false
      sub_spec_map = idx.def_map_for(sub_a_state.id)
      sub_spec_map.lookup_path("SubSpecB").should_not be_nil
      sub_b_state = vfs.open(VFS.uri_for(sub_b_path), File.read(sub_b_path), 1)
      idx.unchanged_for_open?(sub_b_state).should be_true
      idx.def_map_for(sub_b_state.id).should be(sub_spec_map)

      # A newly created disk spec joining an already-built spec group invalidates only that spec view.
      new_spec_path = File.join(root, "spec/two_spec.cr")
      File.write(new_spec_path, "require \"./spec_helper\"\nclass Two; end\n")
      new_spec_state = vfs.open(VFS.uri_for(new_spec_path), File.read(new_spec_path), 1)
      idx.update(new_spec_state).should be_true
      idx.last_update_reason.should eq Index::UpdateReason::RebuildNewEntry
      idx.live_map?(spec_map).should be_false
      idx.live_map?(proj_map).should be_true
      idx.def_map_for(spec_one_id).lookup_path("Two").should_not be_nil
    end
  end

  it "detects unchanged files on initial didOpen and evicts non-spec views before spec views (#98)" do
    with_project({
      "shard.yml"           => "name: open_demo\ntargets:\n  open_demo:\n    main: src/app.cr\n",
      "src/app.cr"          => "class App; end\n",
      "spec/spec_helper.cr" => "require \"../src/app\"\n",
      "spec/app_spec.cr"    => "require \"./spec_helper\"\nclass SpecA; end\n",
      "tool1.cr"            => "class T1; end\n",
      "tool2.cr"            => "class T2; end\n",
    }) do |root|
      vfs = VFS.new
      adapter = MemoryCacheAdapter.new
      idx = Index.new(project(root), vfs)
      idx.cache_adapter = adapter
      idx.load(workers: 1)

      app_path = File.join(root, "src/app.cr")
      app_uri = VFS.uri_for(app_path)
      same_state = vfs.open(app_uri, File.read(app_path), 1)
      idx.unchanged_for_open?(same_state).should be_true

      # Cache-hit index also recognizes unchanged disk text on initial open.
      vfs2 = VFS.new
      idx2 = Index.new(project(root), vfs2)
      idx2.cache_adapter = adapter
      idx2.load(workers: 1)
      idx2.parsed.should eq 0
      same_state2 = vfs2.open(app_uri, File.read(app_path), 1)
      idx2.unchanged_for_open?(same_state2).should be_true

      # Modified buffer text is not unchanged.
      vfs2.close(app_uri, reload: false)
      dirty_state = vfs2.open(app_uri, "class AppChanged; end\n", 2)
      idx2.unchanged_for_open?(dirty_state).should be_false

      # Eviction prefers loose file views over grouped spec views even when spec is older.
      idx.max_non_project_views = 2
      spec_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/app_spec.cr")))
      t1_id = vfs.id_for(VFS.uri_for(File.join(root, "tool1.cr")))
      t2_id = vfs.id_for(VFS.uri_for(File.join(root, "tool2.cr")))
      spec_map = idx.def_map_for(spec_id)
      t1_map = idx.def_map_for(t1_id)
      t2_map = idx.def_map_for(t2_id)
      idx.live_map?(spec_map).should be_true
      idx.live_map?(t1_map).should be_false
      idx.live_map?(t2_map).should be_true
    end
  end
end

private class MemoryCacheAdapter < Workspace::CacheAdapter
  class MissToken < CommitToken
    getter path : String

    def initialize(@path : String)
    end
  end

  getter commits = 0
  getter flushes = 0
  getter expansion_flushes = 0
  @cached = {} of String => {Items::ItemTree, Set(UInt64)?}

  def load_file(
    path : String,
    is_library : Bool,
    parse_and_lower : String -> Items::ItemTree,
    words_of : String -> Set(UInt64),
  ) : {Items::ItemTree, Set(UInt64)?, Bool, CommitToken?}
    if hit = @cached[path]?
      return {hit[0], hit[1], false, nil}
    end
    text = File.read(path)
    words = is_library ? nil : words_of.call(text)
    {parse_and_lower.call(text), words, true, MissToken.new(path)}
  end

  def commit(token : CommitToken, items : Items::ItemTree, words : Set(UInt64)?) : Nil
    return unless token.is_a?(MissToken)
    @cached[token.path] = {items, words}
    @commits += 1
  end

  def flush : Nil
    @flushes += 1
  end

  def flush_expansions : Nil
    @expansion_flushes += 1
  end
end

describe "spec program views" do
  it "shares helpers and optional library entries without leaking them to the main program" do
    with_project({
      "shard.yml"              => "name: app\n",
      "src/app.cr"             => "class App; end",
      "src/cli.cr"             => "require \"./cli/run\"\n",
      "src/cli/run.cr"         => "class Run; end",
      "src/unused.cr"          => "class Unused; end",
      "spec/spec_helper.cr"    => "require \"../src/app\"\nrequire \"../src/cli\"\n",
      "spec/support/custom.cr" => "require \"../spec_helper\"\n",
      "spec/a_spec.cr"         => "require \"./support/custom\"\nclass SpecA; end",
      "spec/b_spec.cr"         => "require \"../src/app\"\nrequire \"./spec_helper\"\nclass SpecB; end",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      id = ->(path : String) { vfs.id_for(VFS.uri_for(File.join(root, path))) }
      view = idx.def_map_for(id.call("src/cli/run.cr"))
      view.lookup_path("SpecB").should_not be_nil
      view.lookup_path("SpecA").should_not be_nil
      idx.def_map_for(id.call("spec/support/custom.cr")).should be view
      idx.def_map.lookup_path("Run").should be_nil
      idx.isolated_project_file?(id.call("src/unused.cr")).should be_true
      idx.isolated_project_file?(id.call("src/cli.cr")).should be_false
    end
  end
end

describe "optional source programs" do
  it "uses a unique enclosing entry and drops it after a require edit" do
    with_project({
      "shard.yml"        => "name: app\n",
      "src/app.cr"       => "class App; end",
      "src/tools.cr"     => "require \"./app\"\nrequire \"./tools/run\"\nclass Tools; end",
      "src/tools/run.cr" => "class Run; end",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      uri = VFS.uri_for(File.join(root, "src/tools.cr"))
      run = vfs.id_for(VFS.uri_for(File.join(root, "src/tools/run.cr")))
      map = idx.def_map_for(run)
      map.lookup_path("Tools").should_not be_nil
      map.lookup_path("App").should_not be_nil
      idx.built_def_map_for?(run).should be map
      idx.def_map.lookup_path("Tools").should be_nil
      idx.update(vfs.open(uri, "class Tools; end", 1))
      idx.def_map_for(run).lookup_path("Tools").should be_nil
      idx.isolated_project_file?(run).should be_true
    end
  end
end

describe "semantic map residency" do
  it "protects suspended readers through nested scopes and releases them on cancellation" do
    with_project({"shard.yml" => "name: x\n", "src/x.cr" => "class X; end", "a.cr" => "class A; end", "b.cr" => "class B; end"}) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      idx.max_non_project_views = 1
      a = vfs.id_for(VFS.uri_for(File.join(root, "a.cr")))
      b = vfs.id_for(VFS.uri_for(File.join(root, "b.cr")))
      ready = Channel(Nil).new
      resume = Channel(Nil).new
      done = Channel(Nil).new
      spawn do
        begin
          idx.with_view_leases do
            idx.with_view_leases { idx.def_map_for(a) }
            ready.send(nil)
            resume.receive
            raise Cooperative::Abort.new
          end
        rescue Cooperative::Abort
          done.send(nil)
        end
      end
      ready.receive
      held = idx.built_def_map_for?(a).not_nil!
      active = idx.def_map_for(b)
      idx.live_map?(held).should be_true
      idx.live_map?(active).should be_true
      resume.send(nil)
      done.receive
      idx.live_map?(held).should be_false
      idx.live_map?(active).should be_true
    end
  end

  it "keeps a recently queried view hot across a background scan" do
    with_project({"shard.yml" => "name: x\n", "src/x.cr" => "class X; end", "a.cr" => "class A; end", "b.cr" => "class B; end", "c.cr" => "class C; end"}) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      idx.max_non_project_views = 2
      a, b, c = ["a", "b", "c"].map { |name| vfs.id_for(VFS.uri_for(File.join(root, "#{name}.cr"))) }
      hot = idx.def_map_for(a)
      begin
        Cooperative.arm(1.minute) { false }
        idx.def_map_for(b)
        idx.def_map_for(c)
      ensure
        Cooperative.disarm
      end
      idx.built_def_map_for?(a).should be(hot)
      idx.built_def_map_for?(b).should be_nil
      idx.built_def_map_for?(c).should_not be_nil
    end
  end
end
