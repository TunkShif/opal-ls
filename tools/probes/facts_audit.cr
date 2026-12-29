# Four-configuration (A/B/C/D) compiler dependency audit probe for #82 / #101.
#
# Captures compiler exports once on a stable saved snapshot, builds isolated
# VFS/Index/DefMap/Typing instances for:
#   A: native (project facts off, stdlib facts off)
#   B: project facts only
#   C: stdlib facts only
#   D: both project and stdlib facts
#
# Reports declaration deltas (with same-name native check & span classification),
# attached-body selection funnels (builtin vs non-builtin), ivar_type diffs
# (split by workspace vs shard/stdlib ownership, flagging nested `?` changes),
# local/block-arg and call-resolution diffs across A->B, A->C, A->D, and
# declaration + def-body macro expansion failures.
#
#   bin/probes/facts_audit ROOT [--entry FILE] [--flag FLAG]...
#                               [--mode prod|raw] [--prefix DIR]
#                               [--file-bodies] [--no-stdlib]
#                               [--json OUT.json] [--events OUT.jsonl]
#                               [--top N] [--samples N]
#
# Defaults: --mode prod, --top 25, --samples 5.
require "file_utils"
require "json"
require "../../src/opal"

include Opal

::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))

def usage : NoReturn
  abort "usage: facts_audit ROOT [--entry FILE] [--flag FLAG]... [--mode prod|raw] [--prefix DIR] [--file-bodies] [--no-stdlib] [--json OUT.json] [--events OUT.jsonl] [--top N] [--samples N]"
end

def flag_name(raw : String) : String
  name = raw.starts_with?("-D") ? raw[2..] : raw
  abort "empty --flag" if name.empty?
  name
end

def short_path(path : String?, root : String, stdlib_dir : String?) : String
  return "?" unless path && !path.empty?
  expanded = File.expand_path(path)
  if stdlib_dir && expanded.starts_with?(stdlib_dir)
    return "stdlib/#{expanded[stdlib_dir.size..].lchop('/')}"
  end
  if expanded.starts_with?(root + "/")
    return expanded[(root.size + 1)..]
  end
  expanded
end

def ownership_of(path : String?, root : String, stdlib_dir : String?) : String
  return "unknown" unless path && !path.empty?
  expanded = File.expand_path(path)
  if stdlib_dir && expanded.starts_with?(stdlib_dir)
    return "stdlib"
  end
  if expanded.starts_with?(root + "/")
    rel = expanded[(root.size + 1)..]
    if rel.starts_with?("lib/")
      parts = rel.split('/')
      return parts.size >= 2 ? "lib/#{parts[1]}" : "lib"
    end
    return "workspace"
  end
  "external"
end

def kind_str(kind : Workspace::FactsDelta::Kind) : String
  case kind
  when .missing_owner?  then "missing_owner"
  when .missing_member? then "missing_member"
  when .attached_body?  then "attached_body"
  when .added_ivar?     then "added_ivar"
  else                       "other"
  end
end

def has_unknown_part?(rendered : String) : Bool
  return true if rendered == "?"
  rendered.includes?("(?)") ||
    rendered.includes?(", ?") ||
    rendered.includes?("?, ") ||
    rendered.includes?(" | ?") ||
    rendered.includes?("? | ") ||
    rendered.includes?("(? ") ||
    rendered.includes?(" ?)")
end

def classify_type_change(before : String, after : String) : String
  return "same" if before == after
  return "unknown_to_known" if before == "?"
  return "known_to_unknown" if after == "?"
  b_unk = has_unknown_part?(before)
  a_unk = has_unknown_part?(after)
  return "known_precision_loss" if !b_unk && a_unk
  return "known_precision_gain" if b_unk && !a_unk
  "known_to_other"
end

def native_has_same_name?(map : Semantics::DefMap, owner_name : String, class_level : Bool, name : String) : Bool
  owner = owner_name.empty? ? Semantics::DefMap::PROGRAM : map.lookup_path("::" + owner_name, include_private: true)
  return false unless owner
  key = Semantics::DefMap.member_key(name, class_level)
  sites = map[owner].members[key]? || return false
  sites.any? { |s| !s.item.origin.compiler? && (s.item.kind.def? || s.item.kind.fun?) }
end

def normalize_reason(reason : String) : String
  s = reason.strip.gsub(/\s+/, " ")
  s = s.gsub(/can't resolve path .+ in macro/, "can't resolve path <PATH> in macro")
  s = s.gsub(/can't resolve .+/, "can't resolve <EXPR>")
  s = s.gsub(/undefined macro variable or method '[^']+'/, "undefined macro variable or method '<NAME>'")
  s.size > 120 ? "#{s[0, 120]}..." : s
end

record BindingSample, file : String, line : Int32, name : String, before : String, after : String, category : String do
  include JSON::Serializable
end

record IvarDiffRecord, owner : String, name : String, ownership : String, file : String, producer : String, compiler_type : String, before : String, after : String, category : String do
  include JSON::Serializable
end

record CallDiffRecord, file : String, line : Int32, before_kind : String, after_kind : String, before_targets : Int32, after_targets : Int32 do
  include JSON::Serializable
end

record DefBodyExpEvent, file : String, line : Int32, name : String, ok : Bool, reason : String? do
  include JSON::Serializable
end

class ModelRun
  getter label : String
  getter vfs : VFS
  getter idx : Workspace::Index
  getter target_id : FileId
  getter map : Semantics::DefMap
  getter delta : Workspace::FactsDelta?
  getter failures : Array(Semantics::ExpansionFailure)
  getter def_map_ms : Float64
  getter typing : IDE::Typing
  getter bindings = {} of {String, Int32, String} => String
  getter calls = {} of {String, Int32, UInt32} => {String, Int32}
  getter fact_body_uses = Hash({UInt64, Symbol}, Int32).new(0)
  getter fact_body_meta = {} of {UInt64, Symbol} => {String, String, Int32, Bool}
  getter def_body_expansions = [] of DefBodyExpEvent

  def initialize(
    @label : String,
    proj : Workspace::Project,
    entry_path : String,
    project_facts : Workspace::CompilerFacts?,
    stdlib_facts : Workspace::CompilerFacts?,
    capture_failures : Bool,
    root_dir : String,
    stdlib_dir : String?,
  )
    @vfs = VFS.new
    @idx = Workspace::Index.new(proj, @vfs)
    @failures = [] of Semantics::ExpansionFailure
    if capture_failures
      @idx.on_expansion_failure = ->(f : Semantics::ExpansionFailure) { @failures << f }
    end
    @idx.load
    @target_id = @vfs.id_for(VFS.uri_for(entry_path))
    unless @idx.entry?(@target_id)
      state = @vfs.load(VFS.uri_for(entry_path)) || abort "cannot load #{entry_path}"
      @idx.update(state)
    end
    @idx.facts = project_facts if project_facts
    @idx.stdlib_facts = stdlib_facts if stdlib_facts
    if project_facts || stdlib_facts
      @delta = Workspace::FactsDelta.new(detailed: true)
      @idx.facts_delta = @delta
    end
    built : Semantics::DefMap? = nil
    elapsed = Time.measure { built = @idx.def_map_for(@target_id) }
    @def_map_ms = elapsed.total_milliseconds.round(1)
    @map = built.not_nil!
    @typing = IDE::Typing.new(@map, @vfs, proj.crystal_version)
    @typing.on_fact_body_used = ->(site : Semantics::Site, kind : Symbol) do
      key = {site.item.object_id, kind}
      @fact_body_uses[key] += 1
      unless @fact_body_meta.has_key?(key)
        fpath = VFS.path_for(@vfs.uri(site.file)) || ""
        line = 0
        if File.file?(fpath)
          text = File.read(fpath)
          line = text.byte_slice(0, Math.min(site.item.name_range.start.to_i32, text.bytesize)).count('\n') + 1
        end
        @fact_body_meta[key] = {site.item.name, short_path(fpath, root_dir, stdlib_dir), line, site.item.builtin_macro_item?}
      end
    end
    @typing.on_def_body_expansion = ->(site : Semantics::Site, res : Macros::Result) do
      fpath = VFS.path_for(@vfs.uri(site.file)) || ""
      line = 0
      if File.file?(fpath)
        text = File.read(fpath)
        line = text.byte_slice(0, Math.min(site.item.name_range.start.to_i32, text.bytesize)).count('\n') + 1
      end
      @def_body_expansions << DefBodyExpEvent.new(
        short_path(fpath, root_dir, stdlib_dir),
        line,
        site.item.name,
        !res.text.nil?,
        res.failure.try(&.message),
      )
    end
  end

  def infer_files(paths : Array(String), file_bodies : Bool, root_dir : String, stdlib_dir : String?) : Nil
    paths.each do |path|
      state = @vfs.load(VFS.uri_for(path)) || next
      rel = short_path(path, root_dir, stdlib_dir)
      line_idx = LineIndex.new(state.text)
      bodies = IDE::Bodies.new(state)
      starts = [] of UInt32
      state.tree.walk_code do |n|
        starts << n.start_byte + 1 if n.kind.method_def?
        true
      end
      starts.unshift(0_u32) if file_bodies
      seen = Set(TextRange).new
      starts.each do |s|
        pair = @typing.infer_at(state, bodies, s) || next
        body, inf = pair
        next unless seen.add?(body.range)
        body.bindings.each do |b|
          next unless b.kind.local? || b.kind.block_arg?
          line = line_idx.position(b.name_range.start, PositionEncoding::UTF32).line.to_i + 1
          @bindings[{rel, line, b.name}] = @typing.table.to_s(inf.binding_type(b.id))
        end
        inf.resolutions.each do |eid, res|
          expr = body.expr(eid)
          line = line_idx.position(expr.range.start, PositionEncoding::UTF32).line.to_i + 1
          @calls[{rel, line, expr.range.start}] = {res.kind.to_s, res.candidates.size}
        end
      end
    end
  end
end

# -- CLI argument parsing --

root_arg : String? = nil
entry_arg : String? = nil
prefix_arg : String? = nil
flags = [] of String
mode = "prod"
file_bodies = false
include_stdlib = true
json_path : String? = nil
events_path : String? = nil
top_n = 25
samples_n = 5

i = 0
while i < ARGV.size
  arg = ARGV[i]
  case arg
  when "--entry"
    entry_arg = ARGV[i + 1]? || abort "--entry needs a file"
    i += 2
  when "--flag"
    flags << flag_name(ARGV[i + 1]? || abort "--flag needs a name")
    i += 2
  when "--mode"
    mode = ARGV[i + 1]? || abort "--mode needs prod or raw"
    abort "--mode must be prod or raw" unless mode.in?("prod", "raw")
    i += 2
  when "--prefix"
    prefix_arg = ARGV[i + 1]? || abort "--prefix needs a directory"
    i += 2
  when "--file-bodies"
    file_bodies = true
    i += 1
  when "--no-stdlib"
    include_stdlib = false
    i += 1
  when "--json"
    json_path = ARGV[i + 1]? || abort "--json needs a path"
    i += 2
  when "--events"
    events_path = ARGV[i + 1]? || abort "--events needs a path"
    i += 2
  when "--top"
    top_n = (ARGV[i + 1]? || abort "--top needs an integer").to_i
    i += 2
  when "--samples"
    samples_n = (ARGV[i + 1]? || abort "--samples needs an integer").to_i
    i += 2
  when "-h", "--help"
    usage
  else
    if arg.starts_with?("--")
      abort "unknown option #{arg}"
    elsif root_arg
      usage
    else
      root_arg = File.expand_path(arg)
      i += 1
    end
  end
end

root_dir = root_arg || usage
proj = Workspace::Project.detect(root_dir)
flags.each { |f| proj.flags << f }
crystal = ENV["CRYSTAL"]? || "crystal"

entry_path = if e = entry_arg
               File.expand_path(e)
             elsif first = proj.program_roots.first?
               first
             else
               abort "no entry point found for #{root_dir}; pass --entry FILE"
             end
abort "entry not found: #{entry_path}" unless File.file?(entry_path)

prefix_dir = if p = prefix_arg
               File.expand_path(p)
             elsif Dir.exists?(File.join(root_dir, "src"))
               File.join(root_dir, "src")
             else
               root_dir
             end

# 1. Build Model A (native) first so we also have indexed ItemTrees for prod filtering.
model_a = ModelRun.new("A", proj, entry_path, nil, nil, capture_failures: true, root_dir: root_dir, stdlib_dir: proj.stdlib_dir)

# 2. Capture compiler exports once on the saved snapshot.
roots = [root_dir, File.realpath(root_dir)].uniq
exporter_path = File.tempname("facts-audit-exporter", ".cr")
File.write(exporter_path, Compiler::Exporter.source(roots))

compile_res : Compiler::Job::Result? = nil
compile_ms = Time.measure do
  tc = Compiler::Toolchain.new(crystal, root_dir)
  compile_res = tc.check(entry_path, extra: [exporter_path], flags: flags).wait
end.total_milliseconds.round(1)
File.delete(exporter_path) if File.exists?(exporter_path)

res = compile_res.not_nil!
unless res.success?
  detail = res.launch_error || (res.timed_out ? "timed out" : res.stderr)
  abort "compiler check failed (exit=#{res.exit_code}):\n#{detail}"
end

parsed = Compiler::Exporter::Facts.parse(res.stdout)
raw_methods = parsed.methods || [] of Compiler::Exporter::MethodFact
raw_ivars = parsed.ivars || [] of Compiler::Exporter::IvarFact

prod_methods = Workspace::CompilerFacts.filter_source_defs(
  raw_methods,
  ->(path : String) do
    entry = model_a.idx.entry_for_path?(path) || return nil
    return nil if entry.items.recovered
    return nil unless File.file?(path)
    {File.read(path), entry.items}
  end,
)
selected_methods = mode == "raw" ? raw_methods : prod_methods
project_facts = Workspace::CompilerFacts.snapshot(selected_methods, raw_ivars).prepare

stdlib_facts : Workspace::CompilerFacts? = nil
stdlib_prelude_only = false
stdlib_ms = 0.0
if include_stdlib && (std = proj.stdlib_dir)
  std_exp = Compiler::StdlibExport.new(crystal, std)
  stdlib_ms = Time.measure do
    stdlib_facts = std_exp.run || abort "stdlib facts export failed"
  end.total_milliseconds.round(1)
  stdlib_prelude_only = std_exp.prelude_only?
end

# 3. Build independent B, C, D models.
model_b = ModelRun.new("B", proj, entry_path, project_facts, nil, capture_failures: false, root_dir: root_dir, stdlib_dir: proj.stdlib_dir)
model_c = stdlib_facts ? ModelRun.new("C", proj, entry_path, nil, stdlib_facts, capture_failures: false, root_dir: root_dir, stdlib_dir: proj.stdlib_dir) : nil
model_d = stdlib_facts ? ModelRun.new("D", proj, entry_path, project_facts, stdlib_facts, capture_failures: false, root_dir: root_dir, stdlib_dir: proj.stdlib_dir) : nil

# 4. Collect target files for inference comparison (files indexed under prefix_dir).
infer_paths = [] of String
prefix_slash = prefix_dir.ends_with?('/') ? prefix_dir : prefix_dir + "/"
model_a.idx.each_entry do |_id, e|
  if e.path == prefix_dir || e.path.starts_with?(prefix_slash)
    infer_paths << e.path
  end
end
infer_paths.sort!

models = [model_a, model_b]
models << model_c if model_c
models << model_d if model_d
models.each(&.infer_files(infer_paths, file_bodies, root_dir, proj.stdlib_dir))

# -- Analysis helpers --

def compare_bindings(base : ModelRun, target : ModelRun, samples_n : Int32)
  counts = Hash(String, Int32).new(0)
  samples = Hash(String, Array(BindingSample)).new { |h, k| h[k] = [] of BindingSample }
  all_diffs = [] of BindingSample
  keys = (base.bindings.keys + target.bindings.keys).uniq!.sort!
  keys.each do |k|
    before = base.bindings[k]? || "?"
    after = target.bindings[k]? || "?"
    cat = classify_type_change(before, after)
    counts[cat] += 1
    next if cat == "same"
    rec = BindingSample.new(k[0], k[1], k[2], before, after, cat)
    all_diffs << rec
    samples[cat] << rec if samples[cat].size < samples_n
  end
  {total: keys.size, counts: counts, samples: samples, diffs: all_diffs}
end

def compare_calls(base : ModelRun, target : ModelRun, samples_n : Int32)
  transitions = Hash(String, Int32).new(0)
  target_count_changes = 0
  same_count = 0
  samples = [] of CallDiffRecord
  all_diffs = [] of CallDiffRecord
  keys = (base.calls.keys + target.calls.keys).uniq!.sort!
  keys.each do |k|
    b = base.calls[k]? || {"Missing", 0}
    a = target.calls[k]? || {"Missing", 0}
    if b[0] == a[0] && b[1] == a[1]
      same_count += 1
      next
    end
    if b[0] != a[0]
      transitions["#{b[0]}->#{a[0]}"] += 1
    else
      target_count_changes += 1
    end
    rec = CallDiffRecord.new(k[0], k[1], b[0], a[0], b[1], a[1])
    all_diffs << rec
    samples << rec if samples.size < samples_n
  end
  {total: keys.size, same: same_count, transitions: transitions, target_count_changes: target_count_changes, samples: samples, diffs: all_diffs}
end

def compare_ivars(base : ModelRun, target : ModelRun, root_dir : String, stdlib_dir : String?) : Array(IvarDiffRecord)
  records = [] of IvarDiffRecord
  delta = target.delta || return records
  seen = Set({String, String}).new
  delta.entries.each do |e|
    next unless e.kind.added_ivar?
    next unless seen.add?({e.owner, e.name})
    a_owner = base.map.lookup_path("::" + e.owner, include_private: true)
    b_owner = target.map.lookup_path("::" + e.owner, include_private: true)
    next unless a_owner && b_owner
    a_ctx = Types::DefContext.new(a_owner, base.typing.self_type(a_owner), base.map[a_owner].type_params)
    b_ctx = Types::DefContext.new(b_owner, target.typing.self_type(b_owner), target.map[b_owner].type_params)
    a_ty = base.typing.table.to_s(base.typing.ivar_type(a_owner, e.name, false, a_ctx))
    b_ty = target.typing.table.to_s(target.typing.ivar_type(b_owner, e.name, false, b_ctx))
    cat = classify_type_change(a_ty, b_ty)
    records << IvarDiffRecord.new(
      e.owner,
      e.name,
      ownership_of(e.file, root_dir, stdlib_dir),
      short_path(e.file, root_dir, stdlib_dir),
      e.producer,
      e.header,
      a_ty,
      b_ty,
      cat,
    )
  end
  records
end

def summarize_delta(model : ModelRun, native : ModelRun, root_dir : String, stdlib_dir : String?, top_n : Int32, samples_n : Int32)
  d = model.delta.not_nil!
  same_name = 0
  absent_name = 0
  attached_builtin = 0
  attached_non_builtin = 0
  selected_builtin = 0
  selected_non_builtin = 0
  selected_attached_ids = Set(UInt64).new
  model.fact_body_uses.each_key do |(oid, kind)|
    selected_attached_ids << oid if kind == :attached_body
  end
  synthetic_body_selected = model.fact_body_uses.count { |(_, kind), _| kind == :synthetic_body }
  synthetic_body_calls = model.fact_body_uses.sum { |(_, kind), cnt| kind == :synthetic_body ? cnt : 0 }
  attached_body_calls = model.fact_body_uses.sum { |(_, kind), cnt| kind == :attached_body ? cnt : 0 }

  grouped = Hash({String, String, String, String}, Array(Workspace::FactsDelta::Entry)).new do |h, k|
    h[k] = [] of Workspace::FactsDelta::Entry
  end

  d.entries.each do |e|
    case e.kind
    when .missing_member?
      if native_has_same_name?(native.map, e.owner, e.class_level, e.name)
        same_name += 1
      else
        absent_name += 1
      end
    when .attached_body?
      if e.builtin_macro
        attached_builtin += 1
        selected_builtin += 1 if selected_attached_ids.includes?(e.target_object_id)
      else
        attached_non_builtin += 1
        selected_non_builtin += 1 if selected_attached_ids.includes?(e.target_object_id)
      end
    when .added_ivar?
      next
    end
    grouped[{kind_str(e.kind), e.producer, e.span_kind, e.span_label}] << e
  end

  # Join missing_member entries with Model A expansion failures by file.
  failures_by_file = Hash(String, Array(Semantics::ExpansionFailure)).new { |h, k| h[k] = [] of Semantics::ExpansionFailure }
  native.failures.each do |f|
    if cf = f.call_file
      failures_by_file[short_path(cf, root_dir, stdlib_dir)] << f
    end
  end
  joined_with_failure = 0
  d.entries.each do |e|
    next unless e.kind.missing_member?
    sp = short_path(e.file, root_dir, stdlib_dir)
    if flist = failures_by_file[sp]?
      if flist.any? { |f| (f.call_line - e.line).abs <= 5 || f.call_line <= e.line }
        joined_with_failure += 1
      end
    end
  end

  sorted_groups = grouped.to_a.sort_by! { |(k, list)| {-list.size, k[0], k[1], k[2], k[3]} }
  top_groups = sorted_groups.first(top_n).map do |(k, list)|
    same_in_group = list.count { |e| e.kind.missing_member? && native_has_same_name?(native.map, e.owner, e.class_level, e.name) }
    builtin_in_group = list.count { |e| e.kind.attached_body? && e.builtin_macro }
    {
      kind:             k[0],
      producer:         k[1],
      span_kind:        k[2],
      span_label:       k[3],
      count:            list.size,
      same_name_native: same_in_group,
      builtin_macro:    builtin_in_group,
      samples:          list.first(samples_n).map do |e|
        {
          owner:       e.owner,
          class_level: e.class_level,
          name:        e.name,
          header:      e.header,
          file:        short_path(e.file, root_dir, stdlib_dir),
          line:        e.line,
        }
      end,
    }
  end

  {
    missing_owner:        d.missing_owner_count,
    missing_member:       d.missing_member_count,
    missing_member_macro: d.missing_member_macro_count,
    missing_member_other: d.missing_member_count - d.missing_member_macro_count,
    same_name_native:     same_name,
    absent_name_native:   absent_name,
    joined_with_failure:  joined_with_failure,
    attached_body:        d.attached_body_count,
    attached_builtin:     attached_builtin,
    attached_non_builtin: attached_non_builtin,
    attached_funnel:      {
      selected_builtin:        selected_builtin,
      selected_non_builtin:    selected_non_builtin,
      attached_body_calls:     attached_body_calls,
      synthetic_body_selected: synthetic_body_selected,
      synthetic_body_calls:    synthetic_body_calls,
    },
    added_ivar: d.added_ivar_count,
    top_groups: top_groups,
  }
end

def summarize_ivars(records : Array(IvarDiffRecord), samples_n : Int32)
  by_cat = Hash(String, Int32).new(0)
  by_owner_cat = Hash(String, Hash(String, Int32)).new { |h, k| h[k] = Hash(String, Int32).new(0) }
  samples = Hash(String, Array(IvarDiffRecord)).new { |h, k| h[k] = [] of IvarDiffRecord }
  records.each do |r|
    by_cat[r.category] += 1
    by_owner_cat[r.ownership][r.category] += 1
    next if r.category == "same"
    samples[r.category] << r if samples[r.category].size < samples_n
  end
  {total: records.size, by_category: by_cat, by_ownership: by_owner_cat, samples: samples}
end

delta_b = summarize_delta(model_b, model_a, root_dir, proj.stdlib_dir, top_n, samples_n)
delta_c = model_c ? summarize_delta(model_c, model_a, root_dir, proj.stdlib_dir, top_n, samples_n) : nil
delta_d = model_d ? summarize_delta(model_d, model_a, root_dir, proj.stdlib_dir, top_n, samples_n) : nil

bind_ab = compare_bindings(model_a, model_b, samples_n)
bind_ac = model_c ? compare_bindings(model_a, model_c, samples_n) : nil
bind_ad = model_d ? compare_bindings(model_a, model_d, samples_n) : nil

calls_ab = compare_calls(model_a, model_b, samples_n)
calls_ac = model_c ? compare_calls(model_a, model_c, samples_n) : nil
calls_ad = model_d ? compare_calls(model_a, model_d, samples_n) : nil

ivars_ab_raw = compare_ivars(model_a, model_b, root_dir, proj.stdlib_dir)
ivars_ab = summarize_ivars(ivars_ab_raw, samples_n)
ivars_ad_raw = model_d ? compare_ivars(model_a, model_d, root_dir, proj.stdlib_dir) : [] of IvarDiffRecord
ivars_ad = model_d ? summarize_ivars(ivars_ad_raw, samples_n) : nil

# Group Model A expansion failures & def-body expansion failures.
fail_groups = Hash({String, String}, Array(Semantics::ExpansionFailure)).new { |h, k| h[k] = [] of Semantics::ExpansionFailure }
model_a.failures.each { |f| fail_groups[{f.phase, normalize_reason(f.reason)}] << f }
sorted_fails = fail_groups.to_a.sort_by! { |(k, list)| {-list.size, k[0], k[1]} }

def_body_ok = model_a.def_body_expansions.count(&.ok)
def_body_fail = model_a.def_body_expansions.size - def_body_ok
def_body_fail_groups = Hash(String, Int32).new(0)
model_a.def_body_expansions.each do |ev|
  next if ev.ok
  def_body_fail_groups[normalize_reason(ev.reason || "unknown")] += 1
end

# -- Optional JSONL event stream --
if ep = events_path
  FileUtils.mkdir_p(File.dirname(File.expand_path(ep)))
  File.open(ep, "w") do |io|
    meta = {
      event:               "meta",
      root:                root_dir,
      entry:               short_path(entry_path, root_dir, proj.stdlib_dir),
      mode:                mode,
      crystal_version:     proj.crystal_version,
      target_triple:       proj.target_triple,
      flags:               flags,
      stdlib_prelude_only: stdlib_prelude_only,
    }
    io.puts(meta.to_json)
    model_a.failures.each do |f|
      io.puts({
        event:      "expansion_failure",
        model:      "A",
        phase:      f.phase,
        reason:     f.reason,
        macro_name: f.macro_name,
        macro_file: short_path(f.macro_file, root_dir, proj.stdlib_dir),
        call_file:  short_path(f.call_file, root_dir, proj.stdlib_dir),
        call_line:  f.call_line,
        depth:      f.depth,
      }.to_json)
    end
    model_a.def_body_expansions.each do |ev|
      io.puts({
        event:  "def_body_expansion",
        model:  "A",
        file:   ev.file,
        line:   ev.line,
        name:   ev.name,
        ok:     ev.ok,
        reason: ev.reason,
      }.to_json)
    end
    [{model_b, "B"}, {model_c, "C"}, {model_d, "D"}].each do |m, lbl|
      next unless m
      if d = m.delta
        d.entries.each do |e|
          io.puts({
            event:            "delta",
            model:            lbl,
            kind:             kind_str(e.kind),
            producer:         e.producer,
            ownership:        ownership_of(e.file, root_dir, proj.stdlib_dir),
            owner:            e.owner,
            class_level:      e.class_level,
            name:             e.name,
            header:           e.header,
            file:             short_path(e.file, root_dir, proj.stdlib_dir),
            line:             e.line,
            span_kind:        e.span_kind,
            span_label:       e.span_label,
            builtin_macro:    e.builtin_macro,
            same_name_native: e.kind.missing_member? ? native_has_same_name?(model_a.map, e.owner, e.class_level, e.name) : false,
          }.to_json)
        end
      end
      m.fact_body_uses.each do |(oid, kind), count|
        meta_info = m.fact_body_meta[{oid, kind}]?
        io.puts({
          event:         "fact_body_used",
          model:         lbl,
          kind:          kind.to_s,
          name:          meta_info.try(&.[0]) || "",
          file:          meta_info.try(&.[1]) || "",
          line:          meta_info.try(&.[2]) || 0,
          builtin_macro: meta_info.try(&.[3]) || false,
          selections:    count,
        }.to_json)
      end
    end
    ivars_ab_raw.each do |r|
      next if r.category == "same"
      io.puts({
        event:         "ivar_diff",
        pair:          "A->B",
        owner:         r.owner,
        name:          r.name,
        ownership:     r.ownership,
        file:          r.file,
        producer:      r.producer,
        compiler_type: r.compiler_type,
        before:        r.before,
        after:         r.after,
        category:      r.category,
      }.to_json)
    end
    [{bind_ab, "A->B"}, {bind_ac, "A->C"}, {bind_ad, "A->D"}].each do |bd, pair|
      next unless bd
      bd[:diffs].each do |r|
        io.puts({
          event:    "local_diff",
          pair:     pair,
          file:     r.file,
          line:     r.line,
          name:     r.name,
          before:   r.before,
          after:    r.after,
          category: r.category,
        }.to_json)
      end
    end
    [{calls_ab, "A->B"}, {calls_ac, "A->C"}, {calls_ad, "A->D"}].each do |cd, pair|
      next unless cd
      cd[:diffs].each do |r|
        io.puts({
          event:          "call_diff",
          pair:           pair,
          file:           r.file,
          line:           r.line,
          before_kind:    r.before_kind,
          after_kind:     r.after_kind,
          before_targets: r.before_targets,
          after_targets:  r.after_targets,
        }.to_json)
      end
    end
  end
end

# -- Optional JSON summary --
if jp = json_path
  FileUtils.mkdir_p(File.dirname(File.expand_path(jp)))
  summary_json = {
    meta: {
      root:                root_dir,
      entry:               short_path(entry_path, root_dir, proj.stdlib_dir),
      prefix:              short_path(prefix_dir, root_dir, proj.stdlib_dir),
      mode:                mode,
      file_bodies:         file_bodies,
      inferred_files:      infer_paths.size,
      crystal_version:     proj.crystal_version,
      target_triple:       proj.target_triple,
      flags:               flags,
      stdlib_enabled:      !stdlib_facts.nil?,
      stdlib_prelude_only: stdlib_prelude_only,
    },
    timing_ms: {
      compile_project: compile_ms,
      compile_stdlib:  stdlib_ms,
      def_map_A:       model_a.def_map_ms,
      def_map_B:       model_b.def_map_ms,
      def_map_C:       model_c.try(&.def_map_ms),
      def_map_D:       model_d.try(&.def_map_ms),
    },
    exports: {
      project_raw_methods:  raw_methods.size,
      project_prod_methods: prod_methods.size,
      project_ivars:        raw_ivars.size,
      stdlib_methods:       stdlib_facts.try(&.methods.size) || 0,
      stdlib_ivars:         stdlib_facts.try(&.ivars.size) || 0,
    },
    native_A: {
      expansions:          model_a.map.stats.expansions,
      expansion_bytes:     model_a.map.stats.expansion_bytes,
      failed_expansions:   model_a.failures.size,
      any_capped:          model_a.map.stats.any_capped?,
      def_body_exp_ok:     def_body_ok,
      def_body_exp_failed: def_body_fail,
      failure_groups:      sorted_fails.first(top_n).map do |(k, list)|
        {phase: k[0], reason: k[1], count: list.size}
      end,
    },
    deltas: {
      B: delta_b,
      C: delta_c,
      D: delta_d,
    },
    bindings: {
      "A->B": {total: bind_ab[:total], counts: bind_ab[:counts], samples: bind_ab[:samples]},
      "A->C": bind_ac ? {total: bind_ac[:total], counts: bind_ac[:counts], samples: bind_ac[:samples]} : nil,
      "A->D": bind_ad ? {total: bind_ad[:total], counts: bind_ad[:counts], samples: bind_ad[:samples]} : nil,
    },
    calls: {
      "A->B": {total: calls_ab[:total], same: calls_ab[:same], transitions: calls_ab[:transitions], target_count_changes: calls_ab[:target_count_changes]},
      "A->C": calls_ac ? {total: calls_ac[:total], same: calls_ac[:same], transitions: calls_ac[:transitions], target_count_changes: calls_ac[:target_count_changes]} : nil,
      "A->D": calls_ad ? {total: calls_ad[:total], same: calls_ad[:same], transitions: calls_ad[:transitions], target_count_changes: calls_ad[:target_count_changes]} : nil,
    },
    ivars: {
      "A->B": ivars_ab,
      "A->D": ivars_ad,
    },
  }
  File.write(jp, summary_json.to_pretty_json)
end

# -- Human-readable report --
puts "=== facts_audit: #{File.basename(root_dir)} (mode=#{mode}, crystal=#{proj.crystal_version || "?"}, target=#{proj.target_triple}) ==="
puts "  entry:   #{short_path(entry_path, root_dir, proj.stdlib_dir)}  prefix: #{short_path(prefix_dir, root_dir, proj.stdlib_dir)} (#{infer_paths.size} files, file_bodies=#{file_bodies})"
puts "  exports: project methods=#{raw_methods.size} raw / #{prod_methods.size} prod, ivars=#{raw_ivars.size}; stdlib methods=#{stdlib_facts.try(&.methods.size) || 0}, ivars=#{stdlib_facts.try(&.ivars.size) || 0} (prelude_only=#{stdlib_prelude_only})"
puts "  timing:  compile_proj=#{compile_ms}ms compile_std=#{stdlib_ms}ms DefMap(A=#{model_a.def_map_ms}ms B=#{model_b.def_map_ms}ms C=#{model_c.try(&.def_map_ms) || "-"}ms D=#{model_d.try(&.def_map_ms) || "-"}ms)"
puts "  native A: expansions=#{model_a.map.stats.expansions} (#{model_a.map.stats.expansion_bytes} B) failures=#{model_a.failures.size} capped=#{model_a.map.stats.any_capped?} def_body_exp=#{def_body_ok} ok / #{def_body_fail} fail"

puts "\nDeclaration deltas:"
puts "  model  miss_own  miss_mem (macro/other) [same/absent]  attached (builtin/other) [sel_bi/sel_oth]  added_ivar"
[{delta_b, "B (+proj)"}, {delta_c, "C (+std) "}, {delta_d, "D (+both)"}].each do |d, lbl|
  next unless d
  f = d[:attached_funnel]
  puts sprintf(
    "  %-9s %7d  %8d (%5d/%5d) [%4d/%6d]  %8d (%7d/%5d) [%6d/%7d]  %10d",
    lbl,
    d[:missing_owner],
    d[:missing_member],
    d[:missing_member_macro],
    d[:missing_member_other],
    d[:same_name_native],
    d[:absent_name_native],
    d[:attached_body],
    d[:attached_builtin],
    d[:attached_non_builtin],
    f[:selected_builtin],
    f[:selected_non_builtin],
    d[:added_ivar],
  )
end

puts "\nLocal / block-arg binding diffs:"
[{bind_ab, "A->B"}, {bind_ac, "A->C"}, {bind_ad, "A->D"}].each do |bd, pair|
  next unless bd
  c = bd[:counts]
  puts "  #{pair}: total=#{bd[:total]} same=#{c["same"]} ?->known=#{c["unknown_to_known"]} known->?=#{c["known_to_unknown"]} prec_gain=#{c["known_precision_gain"]} prec_loss=#{c["known_precision_loss"]} other=#{c["known_to_other"]}"
  %w(unknown_to_known known_to_unknown known_precision_loss known_precision_gain known_to_other).each do |cat|
    list = bd[:samples][cat]?
    next unless list && !list.empty?
    list.first(samples_n).each do |s|
      puts "    [#{cat}] #{s.file}:#{s.line} #{s.name}: #{s.before} -> #{s.after}"
    end
  end
end

puts "\nCall-resolution diffs:"
[{calls_ab, "A->B"}, {calls_ac, "A->C"}, {calls_ad, "A->D"}].each do |cd, pair|
  next unless cd
  puts "  #{pair}: total=#{cd[:total]} same=#{cd[:same]} target_count_changes=#{cd[:target_count_changes]} transitions=#{cd[:transitions]}"
end

puts "\nInstance variable (ivar_type) diffs:"
[{ivars_ab, "A->B"}, {ivars_ad, "A->D"}].each do |iv, pair|
  next unless iv
  c = iv[:by_category]
  puts "  #{pair}: total=#{iv[:total]} same=#{c["same"]} ?->known=#{c["unknown_to_known"]} known->?=#{c["known_to_unknown"]} prec_gain=#{c["known_precision_gain"]} prec_loss=#{c["known_precision_loss"]} other=#{c["known_to_other"]}"
  iv[:by_ownership].keys.sort!.each do |own|
    oc = iv[:by_ownership][own]
    non_same = oc.reject { |k, _| k == "same" }
    next if non_same.empty?
    puts "    ownership=#{own}: #{non_same}"
  end
  %w(unknown_to_known known_precision_loss known_to_unknown known_precision_gain known_to_other).each do |cat|
    list = iv[:samples][cat]?
    next unless list && !list.empty?
    list.first(samples_n).each do |r|
      puts "    [#{cat}] (#{r.ownership}) #{r.owner}#{r.name}: #{r.before} -> #{r.after} (compiler=#{r.compiler_type})"
    end
  end
end

unless sorted_fails.empty?
  puts "\nNative Model A expansion failures (#{model_a.failures.size} total):"
  sorted_fails.first(15).each do |(k, list)|
    s = list.first
    puts "  #{list.size.to_s.rjust(4)}  [#{k[0]}] #{k[1]}  (e.g. #{short_path(s.call_file, root_dir, proj.stdlib_dir)}:#{s.call_line})"
  end
end

unless def_body_fail_groups.empty?
  puts "\nNative Model A def-body expansion failures (#{def_body_fail} total):"
  def_body_fail_groups.to_a.sort_by! { |(_, cnt)| -cnt }.first(10).each do |(reason, cnt)|
    puts "  #{cnt.to_s.rjust(4)}  #{reason}"
  end
end

[{delta_b, "B (+project)"}, {delta_c, "C (+stdlib)"}].each do |d, lbl|
  next unless d
  groups = d[:top_groups]
  next if groups.empty?
  puts "\nTop delta groups for #{lbl}:"
  groups.first(top_n).each do |g|
    extra = case g[:kind]
            when "missing_member" then " [same_name=#{g[:same_name_native]}]"
            when "attached_body"  then " [builtin=#{g[:builtin_macro]}]"
            else                       ""
            end
    label_txt = g[:span_label].empty? ? "-" : g[:span_label]
    puts "  #{g[:count].to_s.rjust(5)}  [#{g[:kind]}] #{g[:span_kind]} (#{label_txt})#{extra}"
    g[:samples].first(2).each do |s|
      sep = s[:owner].empty? ? "" : (s[:class_level] ? "." : "#")
      puts "           #{s[:owner]}#{sep}#{s[:name]}  @ #{s[:file]}:#{s[:line]}"
    end
  end
end
