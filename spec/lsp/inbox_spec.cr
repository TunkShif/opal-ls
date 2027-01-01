require "../spec_helper"

include Opal
include Opal::LSP

private def framed_input(messages) : IO::Memory
  input = IO::Memory.new
  writer = Transport.new(IO::Memory.new, input)
  messages.each { |msg| writer.write(msg.is_a?(String) ? msg : msg.to_json) }
  input.rewind
  input
end

private def change_message(uri, version, text)
  {method: "textDocument/didChange", params: {textDocument: {uri: uri, version: version}, contentChanges: [{text: text}]}}
end

describe Inbox do
  it "honors explicit symbol cancellation without superseding other queries or dispatching edits" do
    input = framed_input([
      {id: 1, method: "workspace/symbol", params: {query: "w"}},
      {id: 2, method: "workspace/symbol", params: {query: "wi"}},
      {method: "$/cancelRequest", params: {id: 1}},
      change_message("file:///tmp/example.cr", 2, "class Window; end"),
    ])
    inbox = Inbox.new(Transport.new(input, IO::Memory.new))
    Fiber.yield
    first = inbox.receive.as(Message)
    error = expect_raises(ResponseError) { inbox.foreground(first) { fail "cancelled search started" } }
    error.code.should eq ErrorCode::RequestCancelled
    second = inbox.receive.as(Message)
    inbox.foreground(second) { second.params["query"].as_s }.should eq "wi"
    inbox.receive.as(Message).method.should eq "$/cancelRequest"
    inbox.receive.as(Message).method.should eq "textDocument/didChange"
  end

  it "combines adjacent versions without crossing requests, files or lifecycle events" do
    path = "file:///tmp/change.cr"
    other = "file:///tmp/other.cr"
    input = framed_input([
      change_message(path, 2, "start"),
      change_message(path, 3, "next"),
      {id: 1, method: "textDocument/selectionRange", params: {textDocument: {uri: path}}},
      change_message(path, 4, "last"),
      change_message(other, 2, "other"),
      {method: "textDocument/didClose", params: {textDocument: {uri: path}}},
    ])
    inbox = Inbox.new(Transport.new(input, IO::Memory.new))
    Fiber.yield
    batch = inbox.receive.as(Message)
    batch.params["textDocument"]["version"].as_i.should eq 3
    batch.params["contentChanges"].as_a.map(&.["text"].as_s).should eq ["next"]
    barrier = inbox.receive.as(Message)
    inbox.foreground(barrier) { 42 }.should eq 42
    inbox.receive.as(Message).params["textDocument"]["version"].as_i.should eq 4
    inbox.receive.as(Message).params["textDocument"]["uri"].as_s.should eq other
    inbox.receive.as(Message).method.should eq "textDocument/didClose"
    inbox.receive.should be_nil
  end

  it "keeps malformed ranges separate and recognizes aliases without applying future edits" do
    path = "file:///tmp/main.cr"
    rename = "file:///alias/main.cr"
    input = framed_input([
      change_message(path, 2, "a"),
      {method: "textDocument/didChange", params: {textDocument: {uri: path, version: 3},
                                                  contentChanges: [{range: {start: {line: -1, character: 0}}, text: "b"}]}},
      change_message(path, 4, "c"),
      {id: 12, method: "textDocument/hover", params: {textDocument: {uri: path}}},
      change_message(rename, 5, "d"),
    ])
    inbox = Inbox.new(Transport.new(input, IO::Memory.new), ->(uri : String) { uri == rename ? path : uri })
    Fiber.yield
    [2, 3, 4].each { |v| inbox.receive.as(Message).params["textDocument"]["version"].as_i.should eq v }
    error = expect_raises(ResponseError) { inbox.foreground(inbox.receive.as(Message)) { fail "obsolete request started" } }
    error.code.should eq ErrorCode::ContentModified
    inbox.receive.as(Message).params["textDocument"]["version"].as_i.should eq 5
  end

  it "unwinds an active build for new input and leaves the edit queued" do
    path = "file:///tmp/current.cr"
    reader, writer = IO.pipe
    inbox = Inbox.new(Transport.new(reader, IO::Memory.new))
    request = Message.new("textDocument/inlayHint", 1_i64, JSON.parse({textDocument: {uri: path}}.to_json))
    error = expect_raises(ResponseError) do
      inbox.foreground(request) do
        Transport.new(IO::Memory.new, writer).write(change_message(path, 2, "edited").to_json)
        writer.close
        deadline = Time.instant + 2.seconds
        while Time.instant < deadline
          inbox.foreground_checkpoint
        end
      end
    end
    error.code.should eq ErrorCode::ContentModified
    inbox.receive.as(Message).params["textDocument"]["version"].as_i.should eq 2
    inbox.receive.should be_nil
  ensure
    writer.try &.close
    reader.try &.close
  end

  it "preserves cancellation IDs, UTF-16 edit order, request barriers and shutdown over the transport" do
    path = "file:///tmp/edits.cr"
    doc = {uri: path}
    input = framed_input([
      {method: "initialize", id: 1, params: {capabilities: {} of String => String}},
      {method: "initialized", params: {} of String => String},
      {method: "textDocument/didOpen", params: {textDocument: {uri: path, version: 1, text: "def a\nend\n"}}},
      {method: "textDocument/hover", id: "old", params: {textDocument: doc}},
      change_message(path, 2, "def a(😀x)\nend\n"),
      {method: "textDocument/didChange", params: {textDocument: {uri: path, version: 3},
                                                  contentChanges: [{range: {start: {line: 0, character: 6}, end: {line: 0, character: 9}}, text: "y"}]}},
      {method: "opal/syntaxTree", id: 2, params: {textDocument: doc}},
      change_message(path, 4, "1\n"),
      {method: "textDocument/completion", id: "current", params: {textDocument: doc}},
      {method: "$/cancelRequest", params: {id: "current"}},
      "{bad json",
      {method: "shutdown", id: 3},
      {method: "exit"},
    ])
    output = IO::Memory.new
    server = Server.new(Transport.new(input, output))
    server.project_factory = ->(root : String) { Workspace::Project.new(File.tempname, ["lib"], nil, nil, "x86_64-unknown-linux-gnu") }
    server.index_workers = 1
    server.run.should eq 0
    state = server.vfs.file?(path).not_nil!
    state.text.should eq "1\n"
    state.version.should eq 4
    replies = Transport.new(output.rewind, IO::Memory.new)
    results = [] of JSON::Any
    while body = replies.read
      reply = JSON.parse(body)
      results << reply unless reply["method"]?
    end
    results.map(&.["id"].raw).should eq [1, "old", 2, "current", nil, 3]
    results[1]["error"]["code"].as_i.should eq -32801
    results[2]["result"].as_s.should contain("param_list")
    results[3]["error"]["code"].as_i.should eq -32800
    results[4]["error"]["code"].as_i.should eq -32700
  end
end
