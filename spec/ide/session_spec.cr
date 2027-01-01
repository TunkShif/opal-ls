require "../spec_helper"
require "../support/prelude"
require "file_utils"

include Opal

private def with_session_project(files : Hash(String, String), stdlib : Hash(String, String)? = nil, & : String, Workspace::Project ->)
  dir = File.tempname("opal-session")
  Dir.mkdir_p(dir)
  files.each do |rel, text|
    full = File.join(dir, rel)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  std_dir = nil
  if stdlib
    std_dir = File.join(dir, ".stdlib")
    Dir.mkdir_p(std_dir)
    stdlib.each do |rel, text|
      full = File.join(std_dir, rel)
      Dir.mkdir_p(File.dirname(full))
      File.write(full, text)
    end
    prelude = stdlib.keys.reject { |k| k.starts_with?("lib_c/") || k == "docs_pseudo_methods.cr" }
    File.write(File.join(std_dir, "prelude.cr"), prelude.map { |k| %(require "./#{k.rchop(".cr")}") }.join('\n'))
  end
  paths = ["lib"] + (std_dir ? [std_dir] : [] of String)
  proj = Workspace::Project.new(dir, paths, std_dir, "1.22.2", "x86_64-unknown-linux-gnu")
  yield dir, proj
ensure
  FileUtils.rm_rf(dir) if dir
end

private def offset_of(text : String, needle : String, shift : Int32 = 0, nth : Int32 = 0) : UInt32
  off = -1
  (nth + 1).times { off = text.byte_index(needle, off + 1).not_nil! }
  (off + shift).to_u32
end

describe IDE::Session do
  it "answers syntax, declaration, and typed queries via single-root constructor without LSP::Server" do
    app_src = <<-CR
      require "./greeter"

      class Base
        def greet(name : String) : String
          name
        end
      end

      class Fancy < Base
        def greet(name : String) : String
          msg = "hi \#{name}"
          [1, 2].map { |n| n + 1 }
          msg
        end

        def run
          g = Fancy.new
          g.greet("world")
        end
      end
      CR
    greeter_src = <<-CR
      class Greeter
        def ping : Int32
          42
        end
      end
      CR

    with_session_project({
      "shard.yml"      => "name: demo\ntargets:\n  demo:\n    main: src/app.cr\n",
      "src/app.cr"     => app_src,
      "src/greeter.cr" => greeter_src,
    }, PRELUDE_FILES) do |root, proj|
      # build_def_map: false keeps syntax-tier queries DefMap-free.
      session = IDE::Session.new(proj, workers: 1, build_def_map: false)
      app_uri = VFS.uri_for(File.join(root, "src/app.cr"))
      res = session.open(app_uri, app_src)
      res.decls_changed.should be_false
      res.reason.should eq Workspace::Index::UpdateReason::Unchanged
      state = res.state.not_nil!

      # Syntax tier: folding, selection, block_form_refactor, syntax_tree — zero DefMap builds.
      session.folding_ranges(state).should_not be_empty
      session.selection_ranges(state, offset_of(app_src, "msg =")).should_not be_empty
      bf = session.block_form_refactor(state, offset_of(app_src, "{ |n|"))
      bf.should be_a(IDE::BlockForm::Edit)
      session.syntax_tree(app_uri).not_nil!.should contain("class_def")
      session.primary_index.rebuilds.should eq 0

      # Declaration tier: document symbols, workspace symbols, links, type hierarchy.
      syms = session.document_symbols(state)
      syms.map(&.name).should eq ["Base", "Fancy"]
      session.workspace_symbols("Greet").map(&.name).should contain("Greeter")
      links = session.document_links(state)
      links.size.should eq 1
      links.first.target.should eq File.join(root, "src/greeter.cr")

      th = session.prepare_type_hierarchy(state, offset_of(app_src, "Fancy")).not_nil!
      th.name.should eq "Fancy"
      session.type_hierarchy_supertypes(th.view_file, th.name, th.private_file).map(&.name).should contain("Base")
      base_th = session.prepare_type_hierarchy(state, offset_of(app_src, "Base")).not_nil!
      session.type_hierarchy_subtypes(base_th.view_file, base_th.name, base_th.private_file).map(&.name).should contain("Fancy")

      # Typed / semantic tier: hover, definition, type_definition, implementation,
      # highlights, references, rename, completion, inlay_hints, signature_help,
      # semantic_tokens, call hierarchy.
      hover = session.hover(state, offset_of(app_src, "g.greet", 2)).not_nil!
      hover.markdown.should contain("def Fancy#greet(name : String) : String")

      defs = session.definition(state, offset_of(app_src, "g.greet", 2))
      defs.size.should eq 1
      defs.first.file.should eq state.id

      tdefs = session.type_definition(state, offset_of(app_src, "g.greet", 0))
      tdefs.size.should eq 1
      tdefs.first.file.should eq state.id

      impls = session.implementation(state, offset_of(app_src, "def greet", 4))
      impls.size.should eq 1

      hls = session.document_highlights(state, offset_of(app_src, "msg", 1))
      hls.size.should eq 2
      hls.first.write.should be_true
      hls.last.write.should be_false

      refs = session.references(state, offset_of(app_src, "g.greet", 2))
      refs.size.should be >= 2

      prep = session.prepare_rename(state, offset_of(app_src, "msg", 1))
      prep.error.should be_nil
      prep.placeholder.should eq "msg"

      ren = session.rename(state, offset_of(app_src, "msg", 1), "greeting")
      ren.error.should be_nil
      ren.edits.not_nil![state.id].size.should eq 2

      bad_ren = session.rename(state, offset_of(app_src, "msg", 1), "BadConst")
      bad_ren.invalid_name.should be_true
      bad_ren.error.should_not be_nil

      comp = session.completion(state, offset_of(app_src, "g.greet", 2), trigger: ".")
      comp.map(&.label).should contain("greet")

      hints = session.inlay_hints(state, TextRange.new(0_u32, app_src.bytesize.to_u32))
      hints.map(&.label).should contain(" : String")

      sig = session.signature_help(state, offset_of(app_src, %("world"))).not_nil!
      sig.signatures.first.label.should contain("greet(name : String)")

      toks = session.semantic_tokens(state)
      toks.should_not be_empty

      ch = session.prepare_call_hierarchy(state, offset_of(app_src, "def run", 4)).not_nil!
      ch[0].first.site.item.name.should eq "run"
      out_calls = session.outgoing_calls(state, ch[0].first.site.item.range.start)
      out_calls[0].map(&.target.site.item.name).should contain("greet")

      greet_ch = session.prepare_call_hierarchy(state, offset_of(app_src, "def greet", 4, nth: 1)).not_nil!
      in_calls = session.incoming_calls(state, greet_ch[0].first.site.item.range.start)
      in_calls.compact_map { |g| g.caller.try(&.site.item.name) }.should contain("run")

      # Full-text change, close, disk_changed, and observability snapshots.
      edited_src = app_src.sub(%("world"), %("crystal"))
      ch_res = session.change(app_uri, edited_src)
      ch_res.decls_changed.should be_false
      session.memory_stats[:indexes].size.should eq 1
      session.typing_churn_stats[:created].should be >= 1

      close_res = session.close(app_uri)
      close_res.decls_changed.should be_false

      greeter_path = File.join(root, "src/greeter.cr")
      greeter_uri = VFS.uri_for(greeter_path)
      File.write(greeter_path, greeter_src + "\nclass ExtraGreeter; end\n")
      dc_res = session.disk_changed(greeter_uri)
      dc_res.decls_changed.should be_true
      session.primary_index.def_map.lookup_path("ExtraGreeter").should_not be_nil
    end
  end

  it "supports multi-root add_root, remove_root, library seeding, and cross-root queries" do
    root_a_files = {
      "shard.yml"    => "name: alpha\ntargets:\n  alpha:\n    main: src/alpha.cr\n",
      "src/alpha.cr" => "class AlphaThing\n  def id : Int32\n    1\n  end\nend\nAlphaThing.new.id\n",
    }
    root_b_files = {
      "shard.yml"         => "name: beta\ntargets:\n  beta:\n    main: src/beta.cr\n",
      "src/beta.cr"       => "class BetaThing\n  def tag : String\n    \"b\"\n  end\nend\nBetaThing.new.tag\n",
      "src/beta_extra.cr" => "class BetaExtraThing; end\n",
    }

    with_session_project(root_a_files, PRELUDE_FILES) do |dir_a, proj_a|
      with_session_project(root_b_files) do |dir_b, _|
        # Share the same stdlib dir so root B seeds library trees from root A.
        std_dir = proj_a.stdlib_dir
        proj_b = Workspace::Project.new(dir_b, ["lib", std_dir.not_nil!], std_dir, "1.22.2", "x86_64-unknown-linux-gnu")

        session = IDE::Session.new
        configured = [] of String
        idx_a = session.add_root(proj_a, workers: 1, configure: ->(i : Workspace::Index) { configured << i.project.root; nil })
        idx_b = session.add_root(proj_b, workers: 1, configure: ->(i : Workspace::Index) { configured << i.project.root; nil })

        configured.should eq [dir_a, dir_b]
        session.indexes.size.should eq 2
        idx_b.seeded.should be > 0

        # Cross-root workspace_symbols finds symbols from both roots.
        syms = session.workspace_symbols("Thing").map(&.name)
        syms.should contain("AlphaThing")
        syms.should contain("BetaThing")

        # Direct queries route to each file's owning root automatically without `with_index`.
        a_uri = VFS.uri_for(File.join(dir_a, "src/alpha.cr"))
        b_uri = VFS.uri_for(File.join(dir_b, "src/beta.cr"))
        a_state = session.open(a_uri, File.read(File.join(dir_a, "src/alpha.cr"))).state.not_nil!
        b_state = session.open(b_uri, File.read(File.join(dir_b, "src/beta.cr"))).state.not_nil!

        session.hover(a_state, offset_of(a_state.text, ".id", 1)).not_nil!.markdown.should contain("AlphaThing#id")
        session.hover(b_state, offset_of(b_state.text, ".tag", 1)).not_nil!.markdown.should contain("BetaThing#tag")

        # Removing root B drops closed files of root B while transferring any still-open
        # overlays to remaining indexes (matching LSP workspace-folder removal semantics).
        removed = session.remove_root(dir_b)
        removed.should be(idx_b)
        session.indexes.should eq [idx_a]
        after = session.workspace_symbols("Thing").map(&.name)
        after.should contain("AlphaThing")
        after.should contain("BetaThing")
        after.should_not contain("BetaExtraThing")
      end
    end
  end
end

private def dispatch_snapshot(session : IDE::Session, dep : FileState, app : FileState)
  uses = [0, 1].map do |i|
    offset = offset_of(dep.text, "identify", nth: i)
    refs = session.references(dep, offset, include_declaration: false)
    edits = session.rename(dep, offset, "renamed").edits.not_nil!
    {refs.map { |r| {session.vfs.uri(r.file), r.range, r.exact} }.sort_by { |uri, range, _| {uri, range.start} }, edits.transform_keys { |id| session.vfs.uri(id) }.transform_values { |list| list.sort_by { |range, _| range.start } }}
  end
  offset = offset_of(app.text, "identify")
  {uses, session.definition(app, offset).map { |l| {session.vfs.uri(l.file), l.range} }, session.hover(app, offset).try(&.markdown)}
end

describe IDE::Session do
  it "keeps references and rename aligned with fresh dispatch after dependency and overload edits" do
    dep = <<-CR
      class A
        def identify; 1; end
      end
      class B
        def identify; "s"; end
      end
      class Maker
        def make; A.new; end
      end
      CR
    app = "require \"./shapes\"\nMaker.new.make.identify\n"
    with_session_project({
      "shard.yml"     => "name: demo\ntargets:\n  demo:\n    main: src/app.cr\n",
      "src/shapes.cr" => dep,
      "src/app.cr"    => app,
    }, PRELUDE_FILES) do |root, project|
      source = VFS.uri_for(File.join(root, "src/shapes.cr"))
      caller = VFS.uri_for(File.join(root, "src/app.cr"))
      [false, true].each do |warm|
        session = IDE::Session.new(project)
        owner = session.open(source, dep).state.not_nil!
        state = session.open(caller, app).state.not_nil!
        overload = dep + "\nclass A; def identify(x : String); x; end; end\n"
        [dep, dep.sub("A.new", "B.new"), dep, "\n" + dep, dep, overload, dep].each_with_index do |text, i|
          owner = session.change(source, text).state.not_nil! unless i == 0
          if warm
            typing = session.typing(state)
            body = session.bodies(state).file_body
            typing.infer_body(state, body)
            typing.body_call_facts(state, body)
            typing.mark_call_facts_complete(state.id, state.revision, expected_bodies: 1)
          end
          actual = dispatch_snapshot(session, owner, state)
          fresh = IDE::Session.new(project)
          expected = dispatch_snapshot(fresh, fresh.open(source, text).state.not_nil!, fresh.open(caller, app).state.not_nil!)
          actual.should eq expected
          start = offset_of(app, "identify")
          range = TextRange.new(start, start + 8)
          target = text.includes?("B.new") ? 1 : 0
          actual[0][target][0].should eq [{caller, range, true}]
          actual[0][target][1][caller].should eq [{range, "renamed"}]
          actual[0][1 - target][0].should be_empty
          actual[0][1 - target][1].has_key?(caller).should be_false
        end
      end
    end
  end
end

describe "diagnostic dependencies" do
  it "keeps only affected readers after their inference results leave the cache" do
    model = "class Circle\n  def area; 123; end\nend\n"
    app = "require \"./model\"\nrequire \"./other\"\nCircle.new.area.upcase\n"
    other = (0..Types::Engine::MAX_RESULTS).map { |i| "def unrelated_#{i}; 42; end" }.join('\n')
    with_session_project({
      "shard.yml"    => "name: demo\ntargets:\n  demo:\n    main: src/app.cr\n",
      "src/model.cr" => model,
      "src/app.cr"   => app,
      "src/other.cr" => other,
    }, PRELUDE_FILES) do |root, project|
      session = IDE::Session.new(project)
      source = VFS.uri_for(File.join(root, "src/model.cr"))
      session.open(source, model)
      state = session.open(VFS.uri_for(File.join(root, "src/app.cr")), app).state.not_nil!
      unrelated = session.open(VFS.uri_for(File.join(root, "src/other.cr")), other).state.not_nil!
      session.typing(state).infer_body(state, session.bodies(state).file_body)
      session.diagnostics(state).diagnostics.map(&.code).should eq ["call.undefined_method"]
      session.diagnostics(unrelated)
      session.typing(state).memory_stats[:results_total].should eq Types::Engine::MAX_RESULTS
      update = session.change(source, model.sub("123", %("s")))
      update.affected_diagnostics.should eq [state.id]
      session.diagnostics(state).diagnostics.should be_empty
    end
  end
end

describe "semantic view eviction" do
  it "refreshes untouched diagnostics after eviction and rebuilds unsaved navigation from overlays" do
    model = "class Circle\n  def area; 123; end\nend\n"
    caller = "require \"./model\"\nCircle.new.area.upcase\n"
    with_session_project({
      "shard.yml"     => "name: demo\ntargets:\n  demo:\n    main: src/app.cr\n",
      "src/app.cr"    => "class App; end\n",
      "src/model.cr"  => model,
      "src/caller.cr" => "require \"./model\"\n# disk\n",
      "other.cr"      => "class Other; end\n",
    }, PRELUDE_FILES) do |root, project|
      session = IDE::Session.new(project)
      idx = session.index
      idx.max_non_project_views = 1
      source = VFS.uri_for(File.join(root, "src/model.cr"))
      target = VFS.uri_for(File.join(root, "src/caller.cr"))
      session.open(source, model)
      state = session.open(target, caller, 7_i64).state.not_nil!
      other = session.document(VFS.uri_for(File.join(root, "other.cr"))).not_nil!
      session.diagnostics(state).diagnostics.map(&.code).should eq ["call.undefined_method"]
      original = idx.def_map_for(state.id)
      idx.def_map_for(other.id)
      idx.live_map?(original).should be_false
      session.memory_stats[:typings][:count].should eq 0
      changed = model.sub("123", %("s"))
      session.change(source, changed).affected_diagnostics.should eq [state.id]
      session.document(target).should be(state)
      state.version.should eq 7
      session.diagnostics(state).diagnostics.should be_empty
      offset = offset_of(caller, "area")
      fresh = IDE::Session.new(project)
      fresh.open(source, changed)
      expected = fresh.open(target, caller, 7_i64).state.not_nil!
      locations = session.definition(state, offset)
      locations.should_not be_empty
      locations.map { |l| {session.vfs.uri(l.file), l.range} }.should eq(
        fresh.definition(expected, offset).map { |l| {fresh.vfs.uri(l.file), l.range} })
      session.references(state, offset).map { |r| {session.vfs.uri(r.file), r.range, r.exact, r.declaration} }.sort_by { |uri, range, _, _| {uri, range.start} }.should eq(
        fresh.references(expected, offset).map { |r| {fresh.vfs.uri(r.file), r.range, r.exact, r.declaration} }.sort_by { |uri, range, _, _| {uri, range.start} })

      # An unfinished reader owns its map even after the cache drops it.
      scan = session.diagnostic_scan(state, options: IDE::DiagnosticsOptions.new)
      begin
        Cooperative.arm(1.minute, interval: 1) { scan.completed_checks >= 2 }
        expect_raises(Cooperative::Abort) { scan.run }
      ensure
        Cooperative.disarm
      end
      idx.def_map_for(other.id)
      builds = idx.rebuilds
      scan.run.diagnostics.should be_empty
      idx.rebuilds.should eq builds
      # Committing that clean report must preserve the fallback dependency.
      session.change(source, model).affected_diagnostics.should eq [state.id]
      session.diagnostics(state).diagnostics.map(&.code).should eq ["call.undefined_method"]
      session.close(target)
      session.change(source, changed).affected_diagnostics.should be_empty
    end
  end
end

describe "method search coverage" do
  it "reuses only finished searches and refreshes empty searches after edits" do
    src = <<-CR
      class Item
        def probe; 1; end
      end
      def one; Item.new.probe; end
      def two; Item.new.probe; end
      def three; "probe"; end
      CR
    with_session_project({"src/app.cr" => src}, PRELUDE_FILES) do |root, project|
      session = IDE::Session.new(project)
      path = VFS.uri_for(File.join(root, "src/app.cr"))
      state = session.open(path, src).state.not_nil!
      engine = session.typing(state)
      offset = offset_of(src, "probe")
      stop = ->(_progress : String, file : FileId?) {
        raise Cooperative::Abort.new if file.nil?
        nil
      }
      expect_raises(Cooperative::Abort) { session.references(state, offset, on_progress: stop) }
      engine.memory_stats[:call_searches].should eq 0
      found = session.references(state, offset, include_declaration: false)
      found.size.should eq 2
      engine.memory_stats[:call_facts_bodies].should eq 2
      engine.memory_stats[:call_searches].should eq 1
      session.references(state, offset, include_declaration: false, on_progress: stop).should eq found
      empty = session.change(path, src.gsub("Item.new.probe", "1")).state.not_nil!
      session.references(empty, offset, include_declaration: false).should be_empty
      restored = session.change(path, src).state.not_nil!
      session.references(restored, offset, include_declaration: false).should eq found
    end
  end
end

describe "workspace symbol searches" do
  it "narrows the untruncated candidates and preserves exact ranking across backspace and case changes" do
    source = String.build do |io|
      530.times { |i| io << "class Tag" << i << "; end\n" }
      io << "class TagLongUnique; end\n"
    end
    with_session_project({"src/app.cr" => source}) do |_, project|
      session = IDE::Session.new(project, workers: 1)
      first = session.workspace_symbols("tag")
      first.size.should eq IDE::Analysis::MAX_WORKSPACE_SYMBOLS
      first.map(&.name).should_not contain("TagLongUnique")
      first.clear
      session.workspace_symbols("TaGU").map(&.name).should eq ["TagLongUnique"]
      ["ta", "TAG1", "tag", "tgu", "unrelated", ""].each do |q|
        session.workspace_symbols(q).should eq IDE::Analysis.workspace_symbols(session.indexes, q)
      end
    end
  end

  it "agrees with a fresh session after moved declarations, incomplete edits, undo and reopen" do
    initial = "module App\n  class Widget\n    def work; end\n  end\nend\n"
    with_session_project({"src/app.cr" => initial}) do |root, project|
      uri = VFS.uri_for(File.join(root, "src/app.cr"))
      session = IDE::Session.new(project, workers: 1)
      session.open(uri, initial)
      check = ->(text : String) do
        fresh = IDE::Session.new(project, workers: 1)
        fresh.open(uri, text)
        ["w", "wi", "work", "w", "widget"].each do |q|
          session.workspace_symbols(q).should eq IDE::Analysis.workspace_symbols(fresh.indexes, q)
        end
      end
      check.call(initial)
      ["\n\n" + initial, initial.sub("work", "work("), initial.sub("work", "write"), initial, initial.sub("Widget", "Window")].each do |text|
        session.change(uri, text)
        check.call(text)
      end
      session.close(uri)
      check.call(initial)
      session.open(uri, initial)
      check.call(initial)
    end
  end
end
