# Run on a stationary checkout. Each row is an independent, fully finalized
# build. No checkpoint is published and the server never loads this file.
require "json"
require "./support/declaration_prefix"

module DeclarationPrefix
  class Trace
    getter edges = [] of {String, String, Array(FileId)}
    getter? detail : Bool
    getter failures = [] of {String?, Int32, String, String, Int32}
    getter? done = false
    getter layout : Layout? = nil
    getter report : JSON::Any? = nil
    getter started : Time::Instant = Time.instant
    getter paused : Time::Span = Time::Span::ZERO

    def capture(map, files, path, text, hooks, stats, pins, scratch, registrations)
      stop = Time.instant
      @done = true
      @layout = Layout.new(map)
      values = Values.new
      map.constant_values.each_value { |v| values.visit(v) }
      reasons = values.counts.keys.reject("scalar")
      reasons << "pinned_tree" unless pins.empty?
      reasons << "failed_expansion" if stats.failed > 0
      reasons << "incomplete" unless map.incomplete_types.empty?
      reasons << "capped" if stats.any_capped?
      raise "unmapped prelude input" if files.any? { |id| !path.call(id) }
      order = files.map { |id| path.call(id).not_nil! }
      edges = @edges.map { |from, req, ids| {from, req, ids.map { |id| path.call(id).not_nil! }} }
      hashes = files.map { |id| text.call(id).try { |s| StableHash.hash(s) } }
      reasons << "missing_source" if hashes.includes?(nil)
      negative = edges.count { |from, req, targets| targets.empty? && !@project.resolver.found?(req, from) }
      reasons << "negative_require" if negative > 0
      # Time one deliberately strict disk validation. Bypass the index's
      # require cache and include empty, repeated and glob lookups.
      valid = true
      validation = Time.measure do
        files.each_with_index do |id, i|
          valid = false unless text.call(id).try { |s| StableHash.hash(s) } == hashes[i]
        end
        edges.each do |from, req, targets|
          valid = false unless @project.resolver.resolve(req, from) == targets
        end
      end
      reasons << "input_changed" unless valid
      queue = hooks.map { |site, owner| {owner.value, path.call(site.file), site.item.range.start} }
      config = {@project.crystal_version, @project.target_triple, @project.flags.to_a.sort,
                @project.crystal_path, @project.absent_stdlib_env.to_a.sort, Opal::VERSION}
      key = StableHash.hash({config, order, hashes, edges, queue}.to_json)
      @report = JSON.parse({
        manifest: key.to_s(16), declarations: DeclarationPrefix.digest(map).to_s(16), files: files.size, requires: edges.size,
        negative: negative, pending: hooks.size,
        registrations: registrations, reads: map.expansions.expansions.sum(&.reads.size),
        reflected_methods: map.method_reflection_reads.size, types: map.types.size, expansions: stats.expansions,
        failed: stats.failed, failures: @detail ? @failures : nil, constants: map.constant_values.size, values: values.counts,
        node_trees: values.trees.size, builder_pins: pins.size, scratch_trees: scratch,
        expansion_trees: map.expansions.cached_tree_count, blockers: reasons,
        walk_ms: (stop - @started).total_milliseconds, validation_ms: validation.total_milliseconds,
        order: @detail ? order : nil, edges: @detail ? edges : nil, queue: @detail ? queue : nil,
      }.to_json)
      @paused = Time.instant - stop
    end

    def initialize(@project : Workspace::Project, @detail : Bool)
    end
  end
end

# These extensions are compiled only into this probe. Observe the actual DFS
# after the first root unwinds, before the next root or any finished hook.
class Opal::Semantics::DefMapBuilder
  @prefix_trace : DeclarationPrefix::Trace?

  def trace_prefix(trace : DeclarationPrefix::Trace)
    @prefix_trace = trace
    if trace.detail?
      @on_failure = ->(failure : ExpansionFailure) do
        trace.failures << {failure.call_file, failure.call_line, failure.macro_name, failure.reason, @visited.size} unless trace.done?
        nil
      end
    end
    resolve = @resolve_require
    @resolve_require = ->(req : String, from : String) do
      ids = resolve.call(req, from)
      trace.edges << {from, req, ids} unless trace.done?
      ids
    end
  end

  private def walk_file(file : FileId) : Nil
    first = @visited.empty?
    previous_def(file)
    if first && (trace = @prefix_trace)
      trace.capture(@def_map, @visited.to_a, @file_path, @file_text, @finished_hooks, stats,
        @pinned_tree_ids, @syntax_trees.size + @range_trees.size,
        {macros: @known_macro_names.size, shadowed: @shadowed_builtins.size, inherited: @inherited_fired.size})
    end
  end

  def uncached_build(roots)
    @cache = nil
    build(roots)
  end
end

class Opal::Workspace::Index
  def probe_roots(file : FileId?)
    view = file ? view_for(file) : @project_view
    raise "library views have extra inputs outside the root list" if view.same?(@library_view)
    view_roots(view)
  end
end

include Opal
::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))
verify = !!ARGV.delete("--verify")
detail = !!ARGV.delete("--trace")
root = File.expand_path(ARGV.shift? || abort "usage: declaration_prefix ROOT [--trace] [--verify] [FILE ...]")
project = Workspace::Project.detect(root)
prelude = project.prelude || abort "no prelude"
vfs = VFS.new
index = Workspace::Index.new(project, vfs)
index.load
# Establish real membership (including generated requires) and warm the
# session expansion cache uniformly before comparing independent builds.
index.def_map
seen = Set(Array(FileId)).new
held : {Semantics::DefMap, UInt64}? = nil
([""] + ARGV).each do |path|
  file = unless path.empty?
    id = vfs.id_for(VFS.uri_for(File.expand_path(path, root)))
    abort "not indexed: #{path}" unless index.entry?(id)
    id
  end
  roots = index.probe_roots(file)
  next unless seen.add?(roots)
  abort "missing prelude root" unless roots.first? == vfs.id_for(VFS.uri_for(prelude)) && index.entry?(roots.first)
  builder = index.preview_builder
  trace = DeclarationPrefix::Trace.new(project, detail)
  builder.trace_prefix(trace)
  map = builder.build(roots)
  elapsed = Time.instant - trace.started - trace.paused
  if verify
    fresh = index.preview_builder
    cold = DeclarationPrefix::Trace.new(project, detail)
    fresh.trace_prefix(cold)
    expected = fresh.uncached_build(roots)
    %w(manifest declarations blockers).each do |key|
      abort "prefix #{key} differs: #{path}" unless cold.report.not_nil![key] == trace.report.not_nil![key]
    end
    digest = DeclarationPrefix.digest(map)
    abort "fresh build differs: #{path}" unless DeclarationPrefix.digest(expected) == digest
    ordinary = file ? index.def_map_for(file) : index.def_map
    abort "ordinary view differs: #{path}" unless DeclarationPrefix.digest(ordinary) == digest
    if prior = held
      GC.collect
      abort "held map changed: #{path}" unless DeclarationPrefix.digest(prior[0]) == prior[1]
    end
    held = {ordinary, digest}
  end
  puts({view: path.empty? ? "project" : path, prefix: trace.report.not_nil!,
        copy: trace.layout.not_nil!.projection(map), total_ms: elapsed.total_milliseconds,
        program_order: detail ? builder.visited.map { |id| index.entry?(id).try(&.path) } : nil,
        visited: builder.visited.size, constants: map.constant_values.size, expansions: map.stats.expansions, capped: map.stats.any_capped?,
        cold_failures: verify && detail ? cold.try(&.failures) : nil, verified: verify}.to_json)
end
