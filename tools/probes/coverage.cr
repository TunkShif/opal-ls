# Inference coverage: share of locals and block args with a known type in
# every def of indexed files under PREFIX.
#
#   bin/probes/coverage ROOT PREFIX     e.g. bin/probes/coverage $PWD $PWD/src
#
# ENV: N=files limit, SHOW=1 samples unknown locals. Also lists defs slower
# than 5 ms. Set PREPARED_BODIES=0 to measure without prepared body
# retention, or a positive capacity to compare latency and memory.
require "../../src/opal"
root = ARGV[0]
proj = Opal::Workspace::Project.detect(root)
vfs = Opal::VFS.new
idx = Opal::Workspace::Index.new(proj, vfs)
idx.load
# One Typing per program view (a stdlib file outside the project's
# require closure is a program of its own).
typings = {} of UInt64 => Opal::IDE::Typing
limit = ENV["PREPARED_BODIES"]?.try(&.to_i) || Opal::Types::PreparedBody::Cache::MAX_BODIES
sources = Opal::IDE::Typing::SourceCache.new(max_prepared: limit)
typing_for = ->(f : Opal::FileId) { m = idx.def_map_for(f); typings[m.object_id] ||= Opal::IDE::Typing.new(m, vfs, sources: sources) }
SLOW = [] of {Float64, String}
reasons = Hash(String, Int32).new(0)
known = 0; total = 0; defs = 0
files = [] of String
idx.each_entry { |id, e| files << e.path if e.path.starts_with?(ARGV[1]) }
t = Time.measure do
  files.sort.first(ENV["N"]?.try(&.to_i) || 100000).each do |path|
    state = vfs.load(Opal::VFS.uri_for(path)).not_nil!
    typing = typing_for.call(state.id)
    table = typing.table
    bodies = Opal::IDE::Bodies.new(state)
    nodes = [] of Opal::Syntax::Node
    state.tree.walk_code { |n| nodes << n if n.kind.method_def?; true }
    nodes.each do |n|
      defs += 1
      t0 = Time.instant
      body, inf = typing.infer_at(state, bodies, n.start_byte + 1).not_nil!
      dt = t0.elapsed
      SLOW << {dt.total_milliseconds, "#{File.basename(path)}:#{state.text.byte_slice(0, n.start_byte).count('\n') + 1}"} if dt.total_milliseconds > 5
      body.bindings.each do |b|
        next unless b.kind.local? || b.kind.block_arg?
        total += 1
        if table.unknown?(inf.binding_type(b.id))
          reasons[b.kind.block_arg? ? "block arg" : "local"] += 1
          if ENV["SHOW"]? && rand < 0.08
            line = state.text.byte_slice(0, b.name_range.start).count('\n')
            STDOUT.puts "  #{File.basename(path)}:#{line + 1} #{b.name}: #{state.text.lines[line].strip[0, 90]}"
          end
        else
          known += 1
        end
      end
    end
  end
end
puts "defs=#{defs} locals+blockargs=#{total} typed=#{known} (#{(100.0 * known / total).round(1)}%) time=#{t.total_seconds.round(2)}s unknown=#{reasons}"

computed = 0; hits = 0; completed_hits = 0; provisional_hits = 0; uncached = 0
depth_cuts = 0; total_cuts = 0; shape_fallbacks = 0; combo_truncations = 0
scc_iters = 0; scc_conv = 0; scc_iter_cap = 0; scc_size_cap = 0; scc_budget_cap = 0; scc_merged = 0
max_bucket = 0
typings.each_value do |tp|
  s = tp.summaries
  computed += s.computed
  hits += s.hits
  completed_hits += s.completed_hits
  provisional_hits += s.provisional_hits
  uncached += s.uncached
  depth_cuts += s.depth_cuts
  total_cuts += s.total_cuts
  shape_fallbacks += s.shape_fallbacks
  combo_truncations += s.combo_truncations
  scc_iters += s.scc_iterations
  scc_conv += s.scc_exits_converged
  scc_iter_cap += s.scc_exits_iter_capped
  scc_size_cap += s.scc_exits_size_capped
  scc_budget_cap += s.scc_exits_budget_capped
  scc_merged += s.scc_exits_merged
  max_bucket = Math.max(max_bucket, s.max_shape_bucket_size)
end
puts "solver: computed=#{computed} hits=#{hits} (completed=#{completed_hits} provisional=#{provisional_hits}) " \
     "uncached=#{uncached} depth_cuts=#{depth_cuts} total_cuts=#{total_cuts} " \
     "shape_fallbacks=#{shape_fallbacks} max_shape_bucket=#{max_bucket} combo_truncations=#{combo_truncations} " \
     "scc(iters=#{scc_iters} conv=#{scc_conv} iter_cap=#{scc_iter_cap} size_cap=#{scc_size_cap} budget_cap=#{scc_budget_cap} merged=#{scc_merged})"

SLOW.sort_by(&.[0]).reverse.first(10).each { |x| puts x }
puts "slow defs: #{SLOW.size}, total ms: #{SLOW.sum(&.[0]).round}"

GC.collect
memory = Opal::Platform::Memory.os_stats
bytes = 0_i64
{% if flag?(:darwin) %}
  bytes = memory[:phys_footprint_bytes]
{% else %}
  bytes = memory[:rss_bytes]
{% end %}
puts "prepared: limit=#{limit} #{sources.prepared_bodies.memory_stats} memory_mib=#{(bytes / 1048576.0).round(2)} infer_ms=#{t.total_milliseconds.round(2)}"
