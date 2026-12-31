# Experimental worker boundary. The host owns the private workspace and stdlib.
require "../../../src/opal/ide"
require "json"

class BridgeProbe
  include Opal

  class Invalid < Exception
  end

  @session : IDE::Session?
  @revision = 0_i64
  @failed = false

  def initialize(@root : String, @stdlib : String)
  end

  private def number(data, key)
    value = data[key]?.try(&.as_i64?)
    raise Invalid.new("invalid_request") unless value && 0 <= value <= Int32::MAX
    value
  end

  private def string(data, key)
    data[key]?.try(&.as_s?) || raise Invalid.new("invalid_request")
  end

  private def offset(index, data)
    pos = LineCol.new(number(data, "line").to_u32, number(data, "column").to_u32)
    byte = index.offset(pos, PositionEncoding::UTF16)
    raise Invalid.new("invalid_position") unless index.position(byte, PositionEncoding::UTF16) == pos
    byte
  end

  private def span(index, range)
    first = index.position(range.start, PositionEncoding::UTF16)
    last = index.position(range.end, PositionEncoding::UTF16)
    {start: {line: first.line, column: first.column}, end: {line: last.line, column: last.column}}
  end

  private def location(session, item)
    uri = session.vfs.uri(item.file)
    path = VFS.path_for(uri) || return
    return unless path.starts_with?(@root + "/") || path.starts_with?(@stdlib + "/")
    target = session.vfs.load(uri) || return
    {path: path.sub(@root + "/", "").sub(@stdlib + "/", "/stdlib/"), range: span(target.line_index, item.range)}
  end

  private def query(session, state, data)
    index = state.line_index
    kind = string(data, "kind")
    if kind == "diagnostics"
      return session.diagnostics(state).diagnostics.map do |d|
        {code: d.code, message: d.message, range: span(index, d.range)}
      end
    end
    byte = offset(index, data)
    case kind
    when "hover"
      session.hover(state, byte).try { |h| {markdown: h.markdown, range: span(index, h.range)} }
    when "completion"
      session.completion(state, byte).map(&.label).sort
    when "definition"
      session.definition(state, byte).compact_map { |item| location(session, item) }
    when "references"
      session.references(state, byte).compact_map { |item| location(session, item) }
    else
      raise Invalid.new("unsupported_query")
    end
  end

  def request(raw : String) : String
    id = nil
    raise Invalid.new("restart_required") if @failed
    raise Invalid.new("invalid_json") unless raw.valid_encoding?
    data = JSON.parse(raw).as_h? || raise Invalid.new("invalid_request")
    id = number(data, "id")
    raise Invalid.new("unsupported_version") unless number(data, "v") == 1
    op = string(data, "op")
    if op == "init"
      raise Invalid.new("already_initialized") if @session
      project = Workspace::Project.new(@root, ["lib", @stdlib], @stdlib, "1.22.3", "x86_64-unknown-linux-gnu")
      @session = IDE::Session.new(project, workers: 1)
    else
      session = @session || raise Invalid.new("not_initialized")
      raise Invalid.new("stale_revision") unless number(data, "revision") == @revision
      path = string(data, "path")
      unless path.ends_with?(".cr") && path.split('/').all? { |s| !s.empty? && s != "." && s != ".." && !s.includes?('\\') && !s.includes?('\0') }
        raise Invalid.new("invalid_path")
      end
      uri = VFS.uri_for(File.join(@root, path))
      state = session.vfs.file?(uri)
      if op == "open"
        raise Invalid.new("already_open") if state.try(&.overlay?)
        session.open(uri, string(data, "text"), @revision + 1)
      else
        raise Invalid.new("not_open") unless state && state.overlay?
        case op
        when "query"
          result = query(session, state, data)
          return {v: 1, id: id, revision: @revision, result: result}.to_json
        when "change"
          session.change(uri, string(data, "text"), @revision + 1)
        when "close"
          session.close(uri)
        else
          raise Invalid.new("unsupported_operation")
        end
      end
      @revision += 1
    end
    {v: 1, id: id, revision: @revision, result: true}.to_json
  rescue ex : Invalid
    {v: 1, id: id, revision: @revision, error: ex.message}.to_json
  rescue JSON::ParseException
    {v: 1, id: id, revision: @revision, error: "invalid_json"}.to_json
  rescue
    @failed = true
    {v: 1, id: id, revision: @revision, error: "restart_required"}.to_json
  end
end

{% if flag?(:wasm32) %}
  module ProbeABI
    class_getter bridge = BridgeProbe.new("/workspace", "/stdlib")
    class_property response = ""
  end

  fun opal_boot : Void
    GC.init
    arg0 = "opal".to_unsafe
    Crystal.main_user_code(1, pointerof(arg0))
  end

  fun opal_request(ptr : UInt8*, len : Int32) : UInt8*
    ProbeABI.response = ProbeABI.bridge.request(String.new(ptr, len))
    ProbeABI.response.to_unsafe
  end

  fun opal_response_size : Int32
    ProbeABI.response.bytesize
  end
{% else %}
  bridge = BridgeProbe.new(ARGV[0], ARGV[1])
  STDIN.each_line { |line| puts "REPLY " + bridge.request(line) }
{% end %}
