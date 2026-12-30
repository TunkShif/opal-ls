require "../spec_helper"
require "../support/prelude"
require "file_utils"

include Opal

private def with_expand_session(files : Hash(String, String), stdlib : Hash(String, String)? = nil, & : String, IDE::Session ->)
  dir = File.tempname("opal-expand")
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
  session = IDE::Session.new(proj, workers: 1)
  yield dir, session
ensure
  FileUtils.rm_rf(dir) if dir
end

private def off(text : String, needle : String, shift : Int32 = 0, nth : Int32 = 0) : UInt32
  pos = -1
  (nth + 1).times { pos = text.byte_index(needle, pos + 1).not_nil! }
  (pos + shift).to_u32
end

describe IDE::MacroExpand do
  it "expands declaration macros, multi-step nested macros, hooks, and inline macros (#77)" do
    src = <<-'CR'
      macro inner_flag(name)
        def {{ name.id }}? : Bool
          true
        end
      end

      macro outer_bundle(name)
        inner_flag {{ name }}
        def label_{{ name.id }} : String
          "{{ name.id }}"
        end
      end

      module Auditable
        macro included
          def audited? : Bool
            true
          end
        end

        macro extended
          def self.ext_audited? : Bool
            true
          end
        end
      end

      class Base
        macro inherited
          def from_inherited : Int32
            1
          end
        end
      end

      class Service < Base
        include Auditable
        extend Auditable
        outer_bundle :ready

        macro method_added(method)
          def tracked_{{ method.name.id }} : Bool
            true
          end
        end

        macro finished
          def from_finished : Int32
            99
          end
        end

        {% for tag in [:alpha, :beta] %}
          def tag_{{ tag.id }} : Int32
            0
          end
        {% end %}

        {% if flag?(:linux) %}
          def linux_only : Bool
            true
          end
        {% end %}

        def plain : Int32
          x = 1
          x
        end
      end
      CR

    with_expand_session({
      "shard.yml"  => "name: exp_demo\ntargets:\n  exp_demo:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }, PRELUDE_FILES) do |root, session|
      uri = VFS.uri_for(File.join(root, "src/app.cr"))
      state = session.open(uri, src).state.not_nil!

      # 1. Multi-step nested declaration macro (`outer_bundle` -> `inner_flag`).
      r = session.expand_macro(state, off(src, "outer_bundle :ready", 2))
      r.status.should eq "ok"
      r.expansions.size.should eq 1
      r.expansions[0].original.should eq "outer_bundle :ready"
      r.expansions[0].steps.size.should eq 2
      r.expansions[0].steps[0].source.should contain("inner_flag :ready")
      r.expansions[0].steps[0].macros.map(&.name).should eq ["outer_bundle"]
      r.expansions[0].steps[0].macros[0].location.not_nil!.file.should eq state.id
      r.expansions[0].steps[1].source.should contain("def ready? : Bool")
      r.expansions[0].steps[1].macros.map(&.name).should eq ["inner_flag"]

      # 2. Hooks: `inherited`, `finished`, `included`, `extended`, `method_added`.
      inh = session.expand_macro(state, off(src, "class Service < Base", 6))
      inh.status.should eq "ok"
      inh.expansions.any? { |e| e.steps[0].source.includes?("def from_inherited") && e.steps[0].macros.map(&.name).includes?("inherited") }.should be_true

      fin = session.expand_macro(state, off(src, "macro finished", 6))
      fin.status.should eq "ok"
      fin.expansions[0].steps[0].source.should contain("def from_finished : Int32")
      fin.expansions[0].steps[0].macros[0].name.should eq "finished"

      inc = session.expand_macro(state, off(src, "include Auditable", 2))
      inc.status.should eq "ok"
      inc.expansions[0].steps[0].source.should contain("def audited? : Bool")
      inc.expansions[0].steps[0].macros[0].name.should eq "included"

      ext = session.expand_macro(state, off(src, "extend Auditable", 2))
      ext.status.should eq "ok"
      ext.expansions[0].steps[0].source.should contain("def self.ext_audited? : Bool")
      ext.expansions[0].steps[0].macros[0].name.should eq "extended"

      ma = session.expand_macro(state, off(src, "def plain : Int32", 4))
      ma.status.should eq "ok"
      ma.expansions[0].steps[0].source.should contain("def tracked_plain : Bool")
      ma.expansions[0].steps[0].macros[0].name.should eq "method_added"

      # Negative guard: cursor inside `def plain` body does NOT falsely expand `inherited` or `method_added`.
      body_res = session.expand_macro(state, off(src, "x = 1", 1))
      body_res.status.should eq "failed"

      # 3. Dynamic inline declaration macro (`{% for %}`) from ExpansionStore.
      for_res = session.expand_macro(state, off(src, "{% for tag", 3))
      for_res.status.should eq "ok"
      for_res.expansions[0].steps[0].source.should contain("def tag_alpha : Int32")
      for_res.expansions[0].steps[0].source.should contain("def tag_beta : Int32")

      # 4. Statically resolved inline declaration macro (`{% if flag?(:linux) %}`) on demand.
      if_res = session.expand_macro(state, off(src, "{% if flag?(:linux)", 3))
      if_res.status.should eq "ok"
      if_res.expansions[0].steps[0].source.should contain("def linux_only : Bool")

      # 5. Unsaved buffer edits expand immediately without saving to disk.
      edited = src.sub("outer_bundle :ready", "outer_bundle :unsaved_live")
      state2 = session.change(uri, edited).state.not_nil!
      unsaved_res = session.expand_macro(state2, off(edited, "outer_bundle :unsaved_live", 2))
      unsaved_res.status.should eq "ok"
      unsaved_res.expansions[0].steps[1].source.should contain("def unsaved_live? : Bool")
    end
  end

  it "expands optimized built-ins (with stdlib multi-step and stdlib-free fallback) and surfaces macro failures (#77)" do
    stdlib_props = <<-'CR'
      class Object
        macro getter(*names)
          {% for name in names %}
            @{{ name }}
            def {{ name.var.id }} : {{ name.type }}
              @{{ name.var.id }}
            end
          {% end %}
        end

        macro setter(*names)
          {% for name in names %}
            def {{ name.var.id }}=(@{{ name.var.id }} : {{ name.type }})
            end
          {% end %}
        end

        macro property(*names)
          getter {{ *names }}
          setter {{ *names }}
        end
      end
      CR

    src = <<-'CR'
      macro broken_macro(x)
        {% raise "missing manifest for #{x}" %}
      end

      class Box
        getter size : Int32 = 1
        property label : String = "ok"
        broken_macro :assets
      end
      CR

    # With stdlib macros loaded: expands via stdlib `macro getter`/`property` (multi-step!).
    with_expand_session({
      "shard.yml"  => "name: builtin_demo\ntargets:\n  builtin_demo:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }, PRELUDE_FILES.merge({"object/properties.cr" => stdlib_props})) do |root, session|
      uri = VFS.uri_for(File.join(root, "src/app.cr"))
      state = session.open(uri, src).state.not_nil!

      g = session.expand_macro(state, off(src, "getter size", 2))
      g.status.should eq "ok"
      g.expansions[0].original.should eq "getter size : Int32 = 1"
      g.expansions[0].steps[0].source.should contain("def size : Int32")
      g.expansions[0].steps[0].macros[0].name.should eq "getter"
      props_uri = session.vfs.uri(g.expansions[0].steps[0].macros[0].location.not_nil!.file)
      props_uri.should end_with("object/properties.cr")

      p = session.expand_macro(state, off(src, "property label", 2))
      p.status.should eq "ok"
      p.expansions[0].steps.size.should eq 2
      p.expansions[0].steps[0].source.should contain("getter label : String = \"ok\"")
      p.expansions[0].steps[0].source.should contain("setter label : String = \"ok\"")
      p.expansions[0].steps[1].source.should contain("def label : String")
      p.expansions[0].steps[1].source.should contain("def label=(@label : String)")

      # Failed declaration macro reports its actual failure message cleanly.
      fail_res = session.expand_macro(state, off(src, "broken_macro :assets", 2))
      fail_res.status.should eq "failed"
      fail_res.message.should contain("missing manifest for :assets")
    end

    # Without stdlib macros: built-ins still synthesize readable Crystal code.
    with_expand_session({
      "shard.yml"  => "name: nostd_demo\ntargets:\n  nostd_demo:\n    main: src/app.cr\n",
      "src/app.cr" => "class Mini\n  getter count : Int32\n  forward_missing_to @inner\nend\n",
    }) do |root, session|
      uri = VFS.uri_for(File.join(root, "src/app.cr"))
      state = session.open(uri, File.read(File.join(root, "src/app.cr"))).state.not_nil!

      g = session.expand_macro(state, off(state.text, "getter count", 2))
      g.status.should eq "ok"
      g.expansions[0].steps[0].source.should contain("def count : Int32")

      fm = session.expand_macro(state, off(state.text, "forward_missing_to", 2))
      fm.status.should eq "ok"
      fm.expansions[0].steps[0].source.should contain("macro method_missing(call)")
      fm.expansions[0].steps[0].source.should contain("@inner.{{call}}")
    end
  end

  it "expands value-position macros and inline def-body macro templates (#77)" do
    src = <<-'CR'
      macro double_expr(val)
        ({{ val }}) + ({{ val }})
      end

      class Calc
        def compute(x : Int32) : Int32
          double_expr(x + 1)
        end

        def type_tag : String
          {% if true %}
            "{{ @type.name }}"
          {% else %}
            "none"
          {% end %}
        end
      end

      top = double_expr(21)
      CR

    with_expand_session({
      "shard.yml"  => "name: val_demo\ntargets:\n  val_demo:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }, PRELUDE_FILES) do |root, session|
      uri = VFS.uri_for(File.join(root, "src/app.cr"))
      state = session.open(uri, src).state.not_nil!

      # Value-position macro inside a `def`.
      val_res = session.expand_macro(state, off(src, "double_expr(x + 1)", 2))
      val_res.status.should eq "ok"
      val_res.expansions[0].original.should eq "double_expr(x + 1)"
      val_res.expansions[0].steps[0].source.should eq "(x + 1) + (x + 1)"
      val_res.expansions[0].steps[0].macros[0].name.should eq "double_expr"

      # Inline def-body macro template (`{% if %}` / `{{ @type.name }}`).
      def_res = session.expand_macro(state, off(src, "{% if true %}", 3))
      def_res.status.should eq "ok"
      def_res.expansions[0].steps[0].source.should contain(%("Calc"))
      def_res.expansions[0].steps[0].source.should_not contain(%("none"))

      # Value-position macro inside top-level assignment expression (`top = double_expr(21)`).
      top_res = session.expand_macro(state, off(src, "double_expr(21)", 2))
      top_res.status.should eq "ok"
      top_res.expansions[0].steps[0].source.should eq "(21) + (21)"
    end
  end
end
