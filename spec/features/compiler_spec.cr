require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

describe "entry target resolution and warnings" do
  it "warns once when a shard.yml project has no targets and no conventional src/<name>.cr" do
    with_client({
      "shard.yml"  => "name: my_app\nversion: 0.1.0\n",
      "src/app.cr" => "class App; end\n",
    }) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "src/my_app.cr"
      text.should contain "single-file mode"
      text.should contain "targets"
      text.should contain "compiler.entries"
    end
  end

  it "warns when shard.yml targets.*.main points to missing files" do
    with_client({
      "shard.yml"     => "name: my_app\ntargets:\n  app:\n    main: src/missing.cr\n",
      "src/my_app.cr" => "class App; end\n",
    }) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "targets.*.main"
      text.should contain "src/missing.cr"
      text.should contain "single-file mode"
    end
  end

  it "warns about missing targets even when another target exists" do
    with_client({
      "shard.yml"  => "name: my_app\ntargets:\n  app:\n    main: src/app.cr\n  gone:\n    main: src/gone.cr\n",
      "src/app.cr" => "class App; end\n",
    }) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "src/gone.cr"
      text.should contain "using src/app.cr"
    end
  end

  it "warns when compiler.entries points to missing files" do
    with_client({
      "shard.yml"  => "name: my_app\nversion: 0.1.0\n",
      "src/app.cr" => "class App; end\n",
    }, compiler: {enabled: false, entries: ["src/missing.cr"]}) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "compiler.entries"
      text.should contain "src/missing.cr"
    end
  end

  it "stays silent for valid targets, conventional src/<name>.cr, valid compiler.entries, and loose files" do
    with_client({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => "class App; end\n",
    }) do |c|
      c.notifications("window/showMessage").should be_empty
    end

    with_client({
      "shard.yml"     => "name: my-lib\nversion: 0.1.0\n",
      "src/my-lib.cr" => "module MyLib; end\n",
    }) do |c|
      c.notifications("window/showMessage").should be_empty
    end

    with_client({
      "shard.yml" => "name: crystal-pg\nversion: 0.1.0\n",
      "src/pg.cr" => "module PG; end\n",
    }, compiler: {enabled: false, entries: ["src/pg.cr"]}) do |c|
      c.notifications("window/showMessage").should be_empty
    end

    with_client({"scratch.cr" => "puts 1\n"}) do |c|
      c.notifications("window/showMessage").should be_empty
    end
  end
end

describe "opal/expandMacro" do
  files = {
    "shard.yml"    => "name: x\ntargets:\n  x:\n    main: src/x.cr\n",
    "src/x.cr"     => "require \"./model\"\nputs Model.new.size\n",
    "src/model.cr" => "macro twice(name)\n  def {{name.id}}; 2; end\nend\n\nclass Model\n  x = \"😀\"; getter size : Int32 = 1\n  twice width\nend\n",
  }

  it "expands stdlib built-ins and user macros natively in a required file", tags: "slow" do
    with_client(files, real_stdlib: true) do |c|
      u = c.open("src/model.cr")
      # On `getter`, after the emoji (utf-16 column 12).
      r = c.request("opal/expandMacro", {textDocument: {uri: u}, position: c.pos("src/model.cr", "getter", 2)})
      r["status"].should eq "ok"
      e = r["expansions"][0]
      e["original"].should eq "getter size : Int32 = 1"
      src = e["steps"][0]["source"].as_s
      src.should contain "@size : Int32 = 1"
      src.should contain "def size"
      src.should contain ": Int32"
      m = e["steps"][0]["macros"][0]
      m["name"].should eq "getter"
      m["location"]["uri"].as_s.should end_with "object/properties.cr"

      r = c.request("opal/expandMacro", {textDocument: {uri: u}, position: c.pos("src/model.cr", "twice width")})
      r["status"].should eq "ok"
      r["expansions"][0]["steps"][0]["source"].as_s.should contain "def width"
      r["expansions"][0]["steps"][0]["macros"][0]["location"]["uri"].should eq u
    end
  end

  it "fails softly outside macros and expands unsaved buffers natively" do
    with_client(files) do |c|
      u = c.open("src/model.cr")
      r = c.request("opal/expandMacro", {textDocument: {uri: u}, position: {line: 0, character: 1}})
      r["status"].should eq "failed"

      edited = files["src/model.cr"].sub("twice width", "twice unsaved_width")
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 2}, contentChanges: [{text: edited}]})
      pos = {line: 6, character: 4}
      r2 = c.request("opal/expandMacro", {textDocument: {uri: u}, position: pos})
      r2["status"].should eq "ok"
      r2["expansions"][0]["original"].should eq "twice unsaved_width"
      r2["expansions"][0]["steps"][0]["source"].as_s.should contain "def unsaved_width"
    end
  end
end
