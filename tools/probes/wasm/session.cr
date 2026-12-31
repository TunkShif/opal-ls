# One-shot toolchain check. Run in a fresh module with a private MEMFS.
require "../../../src/opal/ide"
{% unless flag?(:wasm32) %}
  require "file_utils"
{% end %}

include Opal
require "./lifecycle"

def recover
  begin
    raise ArgumentError.new("inner")
  rescue ArgumentError
    raise "outer"
  end
rescue ex
  raise ex unless ex.message == "outer"
  puts "recovered"
end

def probe(root : String)
  recover
  File.write("#{root}/shard.yml", "name: demo\n")
  File.write("#{root}/support.cr", "macro define_answer\n def answer : Int32\n 42\n end\nend\ndefine_answer\n")
  text = "require \"./support\"\nvalue = answer\nvalue\n"
  path = "#{root}/demo.cr"
  File.write(path, text)
  project = Workspace::Project.new(root, ["lib"], nil, "1.22.3", "x86_64-unknown-linux-gnu")
  session = IDE::Session.new(project, workers: 1)
  uri = VFS.uri_for(path)
  state = session.open(uri, text).state.not_nil!
  puts session.hover(state, text.rindex("value").not_nil!.to_u32).not_nil!.markdown
  puts session.definition(state, text.index("answer").not_nil!.to_u32).size
  puts session.semantic_tokens(state).size
  puts session.inlay_hints(state, TextRange.new(0_u32, text.bytesize.to_u32)).size
  100.times do |i|
    state = session.change(uri, text + "# #{i}\n", i.to_i64 + 2).state.not_nil!
    raise "diag" unless session.diagnostics(state).diagnostics.empty?
  end
  GC.collect
  recover
  puts session.hover(state, text.rindex("value").not_nil!.to_u32).not_nil!.markdown
  session.close(uri)
  {% if flag?(:wasm32) %}
    lifecycle(root, "/stdlib") if Dir.exists?("/stdlib")
  {% else %}
    lifecycle(root, ARGV[0]) unless ARGV.empty?
  {% end %}
  puts "SESSION_OK"
end

{% if flag?(:wasm32) %}
  fun opal_probe_run : Void
    GC.init
    arg0 = "opal".to_unsafe
    Crystal.main_user_code(1, pointerof(arg0))
    root = "/tmp/opal-session-probe"
    Dir.mkdir_p(root)
    probe(root)
  end
{% else %}
  root = File.tempname("opal-session-probe")
  Dir.mkdir(root)
  begin
    probe(root)
  ensure
    FileUtils.rm_rf(root)
  end
{% end %}
