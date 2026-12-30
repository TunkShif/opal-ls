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
end
