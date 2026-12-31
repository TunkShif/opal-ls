# Exercise actual stdlib lookup and alternating incremental edits in one session.
def lifecycle(root : String, stdlib : String)
  raise "missing prelude" unless File.file?(File.join(stdlib, "prelude.cr"))
  File.write("#{root}/support.cr", "class Calculator\n def self.double(x : Int32) : Int32\n x * 2\n end\nend\n")
  text = "require \"./support\"\nlabel = \"😀\"; value = Calculator.double(7)\nvalue.to_s\n"
  path = "#{root}/demo.cr"
  File.write(path, text)
  uri = VFS.uri_for(path)
  project = Workspace::Project.new(root, ["lib", stdlib], stdlib, "1.22.3", "x86_64-unknown-linux-gnu")
  start = Time.instant
  session = IDE::Session.new(project, workers: 1)
  puts "METRIC index_ms=#{(Time.instant - start).total_milliseconds}"
  arg = text.byte_index("7").not_nil!.to_u32
  index = LineIndex.new(text)
  pos = index.position(arg, PositionEncoding::UTF16)
  raise "position" unless index.offset(pos, PositionEncoding::UTF16) == arg
  call_offset = text.byte_index("double").not_nil!.to_u32
  member = text.byte_index("to_s").not_nil!.to_u32
  5.times do |batch|
    start = Time.instant
    10.times do |i|
      state = session.open(uri, text).state.not_nil!
      if i == 0
        defs = session.definition(state, call_offset)
        raise "support definition" unless defs.any? { |d| session.vfs.uri(d.file).ends_with?("/support.cr") }
        raise "stdlib definition" unless session.definition(state, member).any? { |d| session.vfs.uri(d.file).includes?(stdlib) }
        raise "completion" unless session.completion(state, member).any? { |item| item.label == "to_s" }
        refs = session.references(state, call_offset)
        raise "references" if refs.empty?
        puts "batch=#{batch} references=#{refs.size} definition=#{defs.first.range.start} utf16=#{pos.column}"
      end
      bad = session.change(uri, 2_i64, [{pos, LineCol.new(pos.line, pos.column + 1), "\"x\""}], PositionEncoding::UTF16).state.not_nil!
      codes = session.diagnostics(bad).diagnostics.map(&.code)
      raise "diagnostics #{codes} #{bad.text} #{session.diagnostics(bad).audit.incomplete_reasons}" unless codes == ["call.no_overload"]
      fixed = session.change(uri, text, 3_i64).state.not_nil!
      raise "stale diagnostics" unless session.diagnostics(fixed).diagnostics.empty?
      session.close(uri)
    end
    elapsed = Time.instant - start
    GC.collect
    stats = GC.stats
    puts "METRIC batch=#{batch} ms=#{elapsed.total_milliseconds} heap=#{stats.heap_size} used=#{stats.heap_size - stats.free_bytes}"
  end
  puts "LIFECYCLE_OK"
end
