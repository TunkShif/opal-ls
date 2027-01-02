# Native diagnostic audit probe for Milestone M4 (#40 / #115-#119).
#
# Runs `Opal::IDE::Session#diagnostics` across every workspace `.cr` file of a
# real project (Opal, Marten, Athena, or compiling fixtures) and reports:
#   - total files audited and elapsed wall time
#   - emitted diagnostics grouped by rule code, with `file:line:col [code] message`
#   - `DiagnosticAudit` accepted / rejected / incomplete telemetry and abstention reasons
#
# Usage:
#   bin/probes/diag_audit ROOT [--prefix DIR]... [--max-tier N]
#                              [--disable RULE]... [--flag FLAG]...
#                              [--no-stdlib] [--max-samples N] [--json OUT.json]
require "json"
require "../../src/opal"

include Opal

::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))

def usage : NoReturn
  abort "usage: diag_audit ROOT [--prefix DIR]... [--max-tier N] [--disable RULE]... [--flag FLAG]... [--no-stdlib] [--max-samples N] [--json OUT.json]"
end

def flag_name(raw : String) : String
  name = raw.starts_with?("-D") ? raw[2..] : raw
  abort "empty --flag" if name.empty?
  name
end

def short_path(path : String, root : String) : String
  expanded = File.expand_path(path)
  if expanded.starts_with?(root + "/")
    expanded[(root.size + 1)..]
  else
    expanded
  end
end

record DiagFinding,
  file : String,
  line : Int32,
  col : Int32,
  code : String,
  severity : String,
  message : String do
  include JSON::Serializable
end

root_arg : String? = nil
prefixes = [] of String
max_tier = 5
disabled_rules = Set(String).new
extra_flags = [] of String
no_stdlib = false
max_samples = 50
json_out : String? = nil

i = 0
while i < ARGV.size
  arg = ARGV[i]
  case arg
  when "--prefix"
    i += 1
    prefixes << (ARGV[i]? || usage).lchop("./").rchop('/')
  when "--max-tier"
    i += 1
    max_tier = (ARGV[i]? || usage).to_i
  when "--disable"
    i += 1
    disabled_rules << (ARGV[i]? || usage)
  when "--flag"
    i += 1
    extra_flags << flag_name(ARGV[i]? || usage)
  when "--no-stdlib"
    no_stdlib = true
  when "--max-samples"
    i += 1
    max_samples = (ARGV[i]? || usage).to_i
  when "--json"
    i += 1
    json_out = ARGV[i]? || usage
  when "-h", "--help"
    usage
  else
    if arg.starts_with?("-") || root_arg
      usage
    end
    root_arg = arg
  end
  i += 1
end

root = File.expand_path(root_arg || usage)
abort "root does not exist: #{root}" unless Dir.exists?(root)

t0 = Time.instant
project = if no_stdlib
            Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
          else
            Workspace::Project.detect(root)
          end
extra_flags.each { |f| project.flags << f }

vfs = VFS.new
session = IDE::Session.new(project, vfs, load: true, build_def_map: true)
idx = session.primary_index
t_load = Time.instant

options = IDE::DiagnosticsOptions.new(
  enabled: true,
  disabled_rules: disabled_rules,
  max_tier: max_tier,
)

# Collect workspace files (exclude `lib/` and stdlib unless explicitly prefixed).
target_files = [] of String
idx.each_entry do |file_id, _entry|
  path = VFS.path_for(vfs.uri(file_id)) || next
  next unless path.ends_with?(".cr")
  next unless path.starts_with?(root + "/")
  rel = path[(root.size + 1)..]
  if prefixes.empty?
    next if rel.starts_with?("lib/") || rel.starts_with?(".shards/")
  else
    next unless prefixes.any? { |p| rel == p || rel.starts_with?(p + "/") }
  end
  target_files << path
end
target_files.sort!

findings = [] of DiagFinding
by_rule = Hash(String, Int32).new(0)
rejected_by_rule = Hash(String, Int32).new(0)
distinct_by_rule = Hash(String, Int32).new(0)
incomplete_by_rule = Hash(String, Int32).new(0)
incomplete_reasons = Hash(String, Int32).new(0)
accepted_total = 0
rejected_total = 0
incomplete_total = 0

target_files.each do |path|
  uri = VFS.uri_for(path)
  state = vfs.read_transient(uri) || next
  begin
    res = session.diagnostics(state, options: options)
    accepted_total += res.audit.accepted
    rejected_total += res.audit.rejected
    incomplete_total += res.audit.incomplete
    res.audit.by_rule.each { |k, v| rejected_by_rule[k] += v }
    # Count a source range once per rule even if multiple instantiations
    # reject it. Evaluation events can also exceed published diagnostics.
    res.diagnostics.uniq { |d| {d.code, d.range} }.each { |d| distinct_by_rule[d.code] += 1 }
    res.audit.incomplete_by_rule.each { |k, v| incomplete_by_rule[k] += v }
    res.audit.incomplete_reasons.each { |k, v| incomplete_reasons[k] += v }
    res.diagnostics.each do |d|
      pos = state.line_index.position(d.range.start, PositionEncoding::UTF8)
      sev = case d.severity
            in .error?       then "error"
            in .warning?     then "warning"
            in .information? then "info"
            in .hint?        then "hint"
            end
      by_rule[d.code] += 1
      findings << DiagFinding.new(
        file: short_path(path, root),
        line: pos.line.to_i + 1,
        col: pos.column.to_i + 1,
        code: d.code,
        severity: sev,
        message: d.message,
      )
    end
  ensure
    state.tree.dispose unless state.overlay?
  end
end

t_done = Time.instant

puts "diag_audit: #{root}"
puts "  prefixes:     #{prefixes.empty? ? "(all workspace excluding lib/)" : prefixes.join(", ")}"
puts "  max_tier:     #{max_tier}"
puts "  files:        #{target_files.size}"
puts "  load+index:   #{(t_load - t0).total_milliseconds.round(1)} ms"
puts "  diag pass:    #{(t_done - t_load).total_milliseconds.round(1)} ms"
puts "  diagnostics:  #{findings.size} (accepted=#{accepted_total}, rejected=#{rejected_total}, incomplete=#{incomplete_total})"

unless by_rule.empty?
  puts "  by rule (diagnostics, distinct sites, rejected events):"
  by_rule.to_a.sort_by { |(k, v)| {-v, k} }.each do |(code, count)|
    puts "    #{code}: #{count}, #{distinct_by_rule[code]}, #{rejected_by_rule[code]}"
  end
end

unless incomplete_reasons.empty?
  puts "  incomplete by rule:"
  incomplete_by_rule.to_a.sort_by { |(k, v)| {-v, k} }.each do |(rule, count)|
    puts "    #{rule}: #{count}"
  end
  puts "  incomplete abstentions:"
  incomplete_reasons.to_a.sort_by { |(k, v)| {-v, k} }.each do |(reason, count)|
    puts "    #{reason}: #{count}"
  end
end

unless findings.empty?
  puts "  findings (showing up to #{max_samples} of #{findings.size}):"
  findings.first(max_samples).each do |f|
    puts "    #{f.file}:#{f.line}:#{f.col} [#{f.code}] (#{f.severity}) #{f.message}"
  end
end

if out_path = json_out
  payload = {
    root:               root,
    prefixes:           prefixes,
    max_tier:           max_tier,
    files:              target_files.size,
    load_ms:            (t_load - t0).total_milliseconds.round(1),
    diag_ms:            (t_done - t_load).total_milliseconds.round(1),
    accepted:           accepted_total,
    rejected:           rejected_total,
    incomplete:         incomplete_total,
    by_rule:            by_rule,
    distinct_by_rule:   distinct_by_rule,
    rejected_by_rule:   rejected_by_rule,
    incomplete_by_rule: incomplete_by_rule,
    incomplete_reasons: incomplete_reasons,
    findings:           findings,
  }
  File.write(out_path, payload.to_pretty_json + "\n")
end
