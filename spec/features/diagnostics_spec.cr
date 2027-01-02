require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

describe "native diagnostics" do
  it "selects the fallback definition and return type for incompatible shared generic restrictions" do
    src = <<-CR
      class V
        def decide(x : T, y : T) forall T; 1; end
        def decide(x, y); "fallback"; end
        def nested(x : Array(T), y : T) forall T; 1; end
        def nested(x, y); "fallback"; end
        def run : String
          decide(1, "s")
        end
        def other : String
          nested([1], "s")
        end
      end
      CR
    with_client({"src/app.cr" => src}, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      c.open("src/app.cr")
      (c.diagnostics("src/app.cr") || [] of JSON::Any).should be_empty
      {"decide(1," => 3, "nested([1]" => 5}.each do |needle, line|
        c.locations("textDocument/definition", "src/app.cr", needle).map(&.line).should eq [line]
        c.hover!("src/app.cr", needle).should contain("String")
      end
    end
  end

  it "publishes live syntax and unresolved require diagnostics on unsaved edits and clears on fix or close" do
    with_client({
      "src/app.cr"    => "require \"./helper\"\nputs 1\n",
      "src/helper.cr" => "x = 1\n",
    }, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      u = c.open("src/app.cr")
      # Clean file never emits spurious empty publishDiagnostics notifications.
      c.notifications("textDocument/publishDiagnostics").should be_empty

      # Introduce an unresolved relative require in an unsaved buffer (v2).
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 2},
        contentChanges: [{text: "require \"./missing\"\nputs 1\n"}],
      })
      notifs = c.notifications("textDocument/publishDiagnostics")
      notifs.size.should eq 1
      notifs.last["version"].as_i64.should eq 2_i64
      diags = notifs.last["diagnostics"].as_a
      diags.size.should eq 1
      d = diags.first
      d["source"].should eq "opal"
      d["code"].should eq "workspace.unresolved_require"
      d["severity"].should eq 1
      d["message"].should eq "can't find file './missing'"
      # Optional LSP fields must be omitted, never serialized as null.
      d.as_h.has_key?("tags").should be_false
      d.as_h.values.none?(&.raw.nil?).should be_true

      # Introduce a syntax error (v3).
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 3},
        contentChanges: [{text: "def broken(\n"}],
      })
      diags = c.diagnostics("src/app.cr").not_nil!
      diags.size.should eq 1
      diags.first["code"].should eq "syntax.error"
      c.notifications("textDocument/publishDiagnostics").last["version"].as_i64.should eq 3_i64

      # Fix the buffer (v4) -> publishes empty array with version 4.
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 4},
        contentChanges: [{text: "require \"./helper\"\nputs 2\n"}],
      })
      c.diagnostics("src/app.cr").should eq [] of JSON::Any
      c.notifications("textDocument/publishDiagnostics").last["version"].as_i64.should eq 4_i64

      # Break again (v5) and close -> clears published diagnostics.
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 5},
        contentChanges: [{text: "require \"./missing\"\n"}],
      })
      c.diagnostics("src/app.cr").not_nil!.size.should eq 1
      c.notify("textDocument/didClose", {textDocument: {uri: u}})
      c.diagnostics("src/app.cr").should eq [] of JSON::Any
    end
  end

  it "respects diagnostics.enabled and diagnostics.disabledRules live via didChangeConfiguration" do
    with_client({
      "src/app.cr" => "require \"./missing\"\ndef broken(\n",
    }, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      c.open("src/app.cr")
      diags = c.diagnostics("src/app.cr").not_nil!
      diags.map(&.["code"].as_s).sort.should eq ["syntax.error", "workspace.unresolved_require"]

      # Disable one rule via configuration update.
      c.notify("workspace/didChangeConfiguration", {
        settings: {opal: {diagnostics: {disabledRules: ["workspace.unresolved_require"]}}},
      })
      diags = c.diagnostics("src/app.cr").not_nil!
      diags.map(&.["code"].as_s).should eq ["syntax.error"]

      # Disable native diagnostics entirely -> clears immediately.
      c.notify("workspace/didChangeConfiguration", {
        settings: {opal: {diagnostics: {enabled: false}}},
      })
      c.diagnostics("src/app.cr").should eq [] of JSON::Any

      # Re-enable -> republishes.
      c.notify("workspace/didChangeConfiguration", {
        settings: {opal: {diagnostics: {enabled: true, disabledRules: [] of String}}},
      })
      diags = c.diagnostics("src/app.cr").not_nil!
      diags.map(&.["code"].as_s).sort.should eq ["syntax.error", "workspace.unresolved_require"]
    end
  end

  it "re-evaluates open buffers when a required file is created on disk" do
    with_client({
      "src/app.cr" => "require \"./later\"\n",
    }, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      c.open("src/app.cr")
      c.diagnostics("src/app.cr").not_nil!.map(&.["code"].as_s).should eq ["workspace.unresolved_require"]

      later_path = File.join(c.root, "src/later.cr")
      File.write(later_path, "module Later; end\n")
      c.notify("workspace/didChangeWatchedFiles", {
        changes: [{uri: VFS.uri_for(later_path), type: 1}],
      })
      c.diagnostics("src/app.cr").should eq [] of JSON::Any
    end
  end

  it "cancels stale debounced diagnostic passes and never publishes superseded versions" do
    with_client({
      "src/app.cr" => "x = 1\n",
    }, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 40}) do |c|
      u = c.open("src/app.cr")
      # Rapid burst: v2 broken -> v3 clean -> v4 broken -> v5 clean.
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 2}, contentChanges: [{text: "def broken(\n"}]})
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 3}, contentChanges: [{text: "x = 2\n"}]})
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 4}, contentChanges: [{text: "require \"./nope\"\n"}]})
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 5}, contentChanges: [{text: "x = 3\n"}]})
      c.wait_diagnostics

      # None of the superseded broken versions (v2 or v4) may ever be published.
      c.notifications("textDocument/publishDiagnostics").should be_empty

      # Now send a broken v6 and wait -> v6 is published once.
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 6}, contentChanges: [{text: "require \"./nope\"\n"}]})
      c.wait_diagnostics
      notifs = c.notifications("textDocument/publishDiagnostics")
      notifs.size.should eq 1
      notifs.last["version"].as_i64.should eq 6_i64
      notifs.last["diagnostics"].as_a.map(&.["code"].as_s).should eq ["workspace.unresolved_require"]
    end
  end

  it "publishes live declaration and control-flow diagnostics with related information" do
    with_client({
      "src/a.cr" => "class Model; end\n",
      "src/b.cr" => "require \"./a\"\nclass Model; end\n",
    }, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      u = c.open("src/b.cr")
      c.notifications("textDocument/publishDiagnostics").should be_empty

      # Introduce reopen kind mismatch, duplicate param, invalid visibility, and invalid jump unsaved.
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 2},
        contentChanges: [{text: "require \"./a\"\nmodule Model; end\nprotected CONST = 1\ndef bad(x, x)\n  break\nend\n"}],
      })
      diags = c.diagnostics("src/b.cr").not_nil!
      codes = diags.map(&.["code"].as_s).sort
      codes.should eq [
        "decl.duplicate_param",
        "decl.invalid_visibility",
        "decl.reopen_kind_mismatch",
        "flow.invalid_jump",
      ]
      reopen = diags.find! { |d| d["code"].as_s == "decl.reopen_kind_mismatch" }
      reopen["relatedInformation"].as_a.size.should eq 1
      reopen["relatedInformation"][0]["location"]["uri"].as_s.should eq c.uri("src/a.cr")
    end
  end

  it "publishes live macro raise and macro argument-binding diagnostics and clears them on edit" do
    with_client({
      "src/app.cr" => "macro make(a, b)\nend\nmake 1, 2\n",
    }, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      u = c.open("src/app.cr")
      c.notifications("textDocument/publishDiagnostics").should be_empty

      # Introduce both an explicit macro raise and a wrong-arity macro call unsaved.
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 2},
        contentChanges: [{text: "macro make(a, b)\nend\n{% raise \"boom\" %}\nmake 1\n"}],
      })
      diags = c.diagnostics("src/app.cr").not_nil!
      diags.map(&.["code"].as_s).sort.should eq ["macro.arity", "macro.raise"]

      # Fix both in v3 -> cleared back to empty.
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 3},
        contentChanges: [{text: "macro make(a, b)\nend\nmake 1, 2\n"}],
      })
      c.diagnostics("src/app.cr").should eq [] of JSON::Any
    end
  end
end

describe "live semantic diagnostics" do
  it "clears a method arity error when an unsaved declaration changes" do
    with_client({"src/app.cr" => ""}, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      u = c.open("src/app.cr")
      text = "class View\n  def render(x); end\nend\nView.new.render\n"
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 2}, contentChanges: [{text: text}]})
      c.diagnostics("src/app.cr").not_nil!.map(&.["code"].as_s).should eq ["call.arity"]
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 3}, contentChanges: [{text: text.sub("(x)", "")}]})
      c.diagnostics("src/app.cr").should eq [] of JSON::Any
    end
  end
end

describe "diagnostics across workspace changes" do
  it "clears native findings when an open document loses its workspace" do
    files = {"app/src/app.cr" => "", "tool/src/tool.cr" => "1.tool_error\n"}
    c = FeatureClient.new(files, PRELUDE_FILES, folders: ["app", "tool"], diagnostics: {enabled: true, debounceMs: 0})
    begin
      c.open("tool/src/tool.cr")
      c.diagnostics("tool/src/tool.cr").not_nil!.map(&.["code"].as_s).should eq ["call.undefined_method"]
      folder = {uri: c.uri("tool"), name: "tool"}
      c.notify("workspace/didChangeWorkspaceFolders", {event: {added: [] of String, removed: [folder]}})
      c.diagnostics("tool/src/tool.cr").should eq [] of JSON::Any
    ensure
      c.cleanup
    end
  end
end

describe "type restriction publication" do
  it "publishes only the current version after a dependency changes during debounce" do
    files = {"src/app.cr" => "require \"./model\"\n", "src/model.cr" => "class Model; end\n"}
    with_client(files, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 30}) do |c|
      u = c.open("src/app.cr")
      model = c.open("src/model.cr")
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 2}, contentChanges: [{text: "require \"./model\"\ndef f : Model; 1; end\n"}]})
      c.notify("textDocument/didChange", {textDocument: {uri: model, version: 2}, contentChanges: [{text: "alias Model = Int32\n"}]})
      c.wait_diagnostics
      c.notifications("textDocument/publishDiagnostics").should be_empty
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 3}, contentChanges: [{text: "def f : Int32; \"text\"; end\n"}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.map(&.["code"].as_s).should eq ["type.return_mismatch"]
      c.notifications("textDocument/publishDiagnostics").last["version"].should eq 3
    end
  end
end

describe "diagnostic scheduling" do
  it "coalesces an open burst and drops closed and superseded documents" do
    files = (0...12).to_h { |i| {"src/file_#{i}.cr", "1.missing_#{i}\n"} }
    with_client(files, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 50}) do |c|
      uris = files.keys.map { |path| c.open(path) }
      c.notify("textDocument/didClose", {textDocument: {uri: uris.first}})
      c.notify("textDocument/didChange", {textDocument: {uri: uris.last, version: 2}, contentChanges: [{text: "1\n"}]})
      c.wait_diagnostics
      reports = c.notifications("textDocument/publishDiagnostics")
      reports.map(&.["uri"].as_s).sort.should eq uris[1...-1].sort
      reports.each { |r| r["diagnostics"].as_a.map(&.["code"].as_s).should eq ["call.undefined_method"] }
    end
  end
end

describe "program overload diagnostics" do
  # Real stdlib exercises command-dependent lib wrappers and skip_file guards.
  it "keeps independent diagnostics through OpenSSL and HTTP imports", tags: "slow" do
    path = "src/demo.cr"
    source = <<-CR
      require "openssl"
      def convert(x : Int32) : Int32
        (x + 1).to_s
      end
      convert(1)
      convert("bad")
      x : Int32 = "bad"
      class Example
        def helper(n : Int32); end
        def run
          helper("wrong")
          self.helper("wrong")
        end
      end
      CR
    files = {"shard.yml" => "name: demo\n", path => source}
    with_client(files, real_stdlib: true, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      uri = c.open(path)
      ["openssl", "http/client", "openssl"].each_with_index do |dependency, i|
        if i > 0
          text = source.sub("openssl", dependency)
          c.notify("textDocument/didChange", {textDocument: {uri: uri, version: i + 1}, contentChanges: [{text: text}]})
        end
        c.wait_diagnostics
        c.diagnostics(path).not_nil!.map(&.["code"].as_s).sort.should eq [
          "call.no_overload", "call.no_overload", "call.no_overload", "type.assign_mismatch", "type.return_mismatch",
        ]
      end
    end
  end

  # Exercise the real prelude, conditional OpenSSL imports and failed
  # generator cache entries together, as in a server entrypoint.
  it "publishes and clears unsaved bare-call errors alongside external generators", tags: "slow" do
    path = "src/demo.cr"
    source = <<-CR
      require "http/client"
      require "./assets"
      def myf(x : Int32) : Int32
        x + 1
      end
      CR
    assets = <<-CR
      module Assets
        macro load
          {{ run "generator" }}
        end
      end
      Assets.load
      {{ system "generator" }}
      CR
    files = {"shard.yml" => "name: demo\n", path => source, "src/assets.cr" => assets}
    with_client(files, real_stdlib: true, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      uri = c.open(path)
      c.wait_diagnostics
      c.diagnostics(path).try(&.should be_empty)
      bad = source.sub(") : Int32", ") : String") + %(\nmyf 233, 233\nmyf "233"\n)
      [bad, source, bad].each_with_index do |text, i|
        c.notify("textDocument/didChange", {textDocument: {uri: uri, version: i + 2}, contentChanges: [{text: text}]})
        c.wait_diagnostics
        ds = c.diagnostics(path).not_nil!
        if text == source
          ds.should be_empty
        else
          ds.map(&.["code"].as_s).sort.should eq %w(call.arity call.no_overload type.return_mismatch)
          ds.select(&.["code"].as_s.starts_with?("call.")).map(&.["range"]["start"]["line"].as_i).sort.should eq [5, 6]
        end
      end
    end
  end

  it "reports an unsaved top-level argument mismatch with the real prelude and clears it on edit", tags: "slow" do
    files = {"shard.yml" => "name: demo\n", "src/demo.cr" => "def double(n : Int32); n * 2; end\n"}
    with_client(files, real_stdlib: true, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      path = "src/demo.cr"
      uri = c.open(path)
      text = files[path] + %(result = double("bad")\n)
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{text: text}]})
      ds = c.diagnostics(path).not_nil!
      ds.map(&.["code"].as_s).should eq ["call.no_overload"]
      ds.first["range"]["start"].should eq JSON.parse(%({"line":1,"character":9}))
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 3}, contentChanges: [{text: text.sub("\"bad\"", "3")}]})
      c.diagnostics(path).should eq [] of JSON::Any
    end
  end
end

describe "cross-file diagnostic dependencies" do
  it "refreshes untouched callers on overlay open, return changes and disk reversion" do
    source = "class Circle\n  def area; 123; end\nend\n"
    corrected = source.sub("123", %("a"))
    files = {
      "shard.yml"     => "name: demo\ntargets:\n  demo:\n    main: src/app.cr\n",
      "src/app.cr"    => "require \"./circle\"\nCircle.new.area.upcase\n",
      "src/circle.cr" => source,
    }
    [0, 20].each do |delay|
      with_client(files, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: delay}) do |c|
        app = c.open("src/app.cr")
        uri = c.uri("src/circle.cr")
        check = ->(error : Bool) do
          c.wait_diagnostics
          published = c.notifications("textDocument/publishDiagnostics").select { |n| n["uri"] == app }
          published.last["version"].as_i64.should eq 1
          codes = published.last["diagnostics"].as_a.map(&.["code"].as_s)
          codes.should eq(error ? ["call.undefined_method"] : [] of String)
        end
        check.call(true)
        c.notify("textDocument/didOpen", {textDocument: {uri: uri, languageId: "crystal", version: 1, text: corrected}})
        check.call(false)
        c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{text: source}]})
        check.call(true)
        c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 3}, contentChanges: [{text: corrected}]})
        check.call(false)
        c.notify("textDocument/didClose", {textDocument: {uri: uri}})
        check.call(true)
        File.write(File.join(c.root, "src/circle.cr"), corrected)
        c.notify("workspace/didChangeWatchedFiles", {changes: [{uri: uri, type: 2}]})
        check.call(false)
        File.delete(File.join(c.root, "src/circle.cr"))
        c.notify("workspace/didChangeWatchedFiles", {changes: [{uri: uri, type: 3}]})
        c.wait_diagnostics
        c.diagnostics("src/app.cr").not_nil!.map(&.["code"].as_s).should contain("workspace.unresolved_require")
      end
    end
  end
end

describe "interrupted diagnostic publication" do
  it "replaces obsolete semantic errors with current syntax findings and clears them on repair" do
    path = "src/app.cr"
    with_client({path => "1.previous_wrong\n"}, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      uri = c.open(path)
      c.server.diagnostic_slice = Time::Span.zero
      c.server.diagnostic_interval = 1
      c.notify("textDocument/didChange", {textDocument:   {uri: uri, version: 2},
                                          contentChanges: [{text: "def broken(\n"}]})
      c.diagnostics(path).not_nil!.map(&.["code"].as_s).should eq ["syntax.error"]
      c.notify("textDocument/didChange", {textDocument:   {uri: uri, version: 3},
                                          contentChanges: [{text: "1\n"}]})
      c.diagnostics(path).should eq [] of JSON::Any
      c.server.diagnostic_slice = 50.milliseconds
      c.wait_diagnostics
      c.notifications("textDocument/publishDiagnostics").map(&.["version"].as_i).should eq [1, 2, 3]
    end
  end

  it "rotates cold documents, publishes local errors and resumes semantic work after repeated exhaustion" do
    files = {"src/app.cr" => "1.previous_wrong\n", "src/shapes.cr" => "1\n"}
    with_client(files, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 5}) do |c|
      app = c.open("src/app.cr")
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.first["message"].as_s.should contain("previous_wrong")
      c.server.diagnostic_slice = Time::Span.zero
      c.server.diagnostic_interval = 1
      shapes = c.open("src/shapes.cr")
      c.notify("textDocument/didChange", {textDocument:   {uri: app, version: 2},
                                          contentChanges: [{text: "require \"./absent\"\n1.new_wrong\n"}]})
      c.notify("textDocument/didChange", {textDocument:   {uri: shapes, version: 2},
                                          contentChanges: [{text: "require \"./other\"\n1.other_wrong\n"}]})
      deadline = Time.instant + 3.seconds
      while c.server.diagnostic_aborts < 45
        raise "worker stopped retrying" if Time.instant > deadline
        sleep 1.millisecond
      end
      reports = c.notifications("textDocument/publishDiagnostics").select { |r| r["version"]? == 2 }
      reports.map(&.["uri"].as_s).sort.should eq [app, shapes].sort
      reports.each { |r| r["diagnostics"].as_a.map(&.["code"].as_s).should eq ["workspace.unresolved_require"] }
      c.server.diagnostic_stalls.should be > 0
      c.server.diagnostic_slice = 50.milliseconds
      c.wait_diagnostics
      {"src/app.cr" => "new_wrong", "src/shapes.cr" => "other_wrong"}.each do |path, name|
        diags = c.diagnostics(path).not_nil!
        diags.map(&.["code"].as_s).should eq ["workspace.unresolved_require", "call.undefined_method"]
        diags.last["message"].as_s.should contain(name)
      end
      c.request("opal/perfStats", {reset: true})["diagnostics"]["aborted_slices"].as_i.should be >= 45
      c.server.diagnostic_aborts.should eq 0
    ensure
      c.server.diagnostic_slice = 50.milliseconds
    end
  end

  it "drops interrupted reports after edits and close followed by reopen at the same version" do
    path = "src/app.cr"
    with_client({path => "1.obsolete\n"}, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      c.server.diagnostic_slice = Time::Span.zero
      c.server.diagnostic_interval = 1
      uri = c.open(path)
      c.notify("textDocument/didChange", {textDocument:   {uri: uri, version: 2},
                                          contentChanges: [{text: "1.superseded\n"}]})
      c.notify("textDocument/didClose", {textDocument: {uri: uri}})
      c.notify("textDocument/didOpen", {textDocument: {uri: uri, languageId: "crystal", version: 1, text: "1.current_wrong\n"}})
      c.server.diagnostic_slice = 50.milliseconds
      c.wait_diagnostics
      reports = c.notifications("textDocument/publishDiagnostics")
      reports.size.should eq 1
      reports.first["version"].should eq 1
      reports.first["diagnostics"].as_a.first["message"].as_s.should contain("current_wrong")
    end
  end
end

describe "syntax recovery during typing" do
  it "clears a repaired macro call before debounce and publishes only the latest semantic result" do
    path = "src/app.cr"
    prefix = <<-CR
      module Env
        macro add_env(name)
          def self.{{ name.id }}?
            true
          end
        end
      end
      Env.add_env :
      CR
    with_client({path => prefix}, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 80}) do |c|
      uri = c.open(path)
      c.wait_diagnostics
      c.diagnostics(path).not_nil!.map(&.["code"].as_s).should eq ["syntax.error"]
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{text: prefix + "a\n1.obsolete\n"}]})
      # No wait or intervening request. The local clear comes from didChange.
      c.diagnostics(path).should eq [] of JSON::Any
      c.notifications("textDocument/publishDiagnostics").last["version"].as_i.should eq 2
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 3}, contentChanges: [{text: prefix + "anewcustom\n1.current_wrong\n"}]})
      c.wait_diagnostics
      c.notifications("textDocument/publishDiagnostics").map(&.["version"].as_i).should eq [1, 2, 3]
      c.diagnostics(path).not_nil!.first["message"].as_s.should contain("current_wrong")
    end
  end

  it "keeps current unresolved requires through recovery without duplicate publication" do
    path = "src/app.cr"
    with_client({path => "def broken(\n"}, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 60}) do |c|
      uri = c.open(path)
      c.wait_diagnostics
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{text: "require \"./missing\"\n"}]})
      c.diagnostics(path).not_nil!.map(&.["code"].as_s).should eq ["workspace.unresolved_require"]
      c.wait_diagnostics
      c.notifications("textDocument/publishDiagnostics").map(&.["version"].as_i).should eq [1, 2]
    end
  end
end

describe "diagnostics for changed block requirements" do
  it "rechecks an unchanged caller when only an annotated dependency body gains or loses yield" do
    plain = "class Visitor; def visit : Nil; nil; end; end"
    files = {"src/app.cr" => %Q(require "./visitor"\nVisitor.new.visit\n), "src/visitor.cr" => plain}
    with_client(files, PRELUDE_FILES, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      uri = c.open("src/visitor.cr")
      c.open("src/app.cr")
      c.wait_diagnostics
      (c.diagnostics("src/app.cr") || [] of JSON::Any).should be_empty
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{text: plain.sub("nil", "yield")}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.map(&.["code"].as_s).should eq ["call.arity"]
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 3}, contentChanges: [{text: plain}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.should be_empty
    end
  end
end

describe "live diagnostics for observed argument types" do
  it "publishes the current failing specialization and clears when the call disappears" do
    source = "def g(x); x.size; end\n"
    with_client({"src/app.cr" => source}, real_stdlib: true, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      uri = c.open("src/app.cr")
      c.wait_diagnostics
      (c.diagnostics("src/app.cr") || [] of JSON::Any).should be_empty
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{text: source + "g(1)"}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.map(&.["code"].as_s).should eq ["call.undefined_method"]
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 3}, contentChanges: [{text: source + %(g("ok"))}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.should be_empty
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 4}, contentChanges: [{text: source + "g(1)"}]})
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 5}, contentChanges: [{text: source}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.should be_empty
    end
  end
end

describe "invalidation of observed argument types" do
  it "refreshes an untouched call when an unsaved dependency changes its inferred return" do
    files = {
      "src/app.cr"   => %Q(require "./input"\ndef measure(x); x.size; end\nmeasure(input_value)\n),
      "src/input.cr" => %(def input_value; "ok"; end),
    }
    with_client(files, real_stdlib: true, diagnostics: {enabled: true, debounceMs: 0}) do |c|
      uri = c.open("src/input.cr")
      c.open("src/app.cr")
      c.wait_diagnostics
      (c.diagnostics("src/app.cr") || [] of JSON::Any).should be_empty
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{text: "def input_value; 1; end"}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.map(&.["code"].as_s).should eq ["call.undefined_method"]
      c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 3}, contentChanges: [{text: files["src/input.cr"]}]})
      c.wait_diagnostics
      c.diagnostics("src/app.cr").not_nil!.should be_empty
    end
  end
end
