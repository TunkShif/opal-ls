require "./transport"
require "./json_rpc"

module Opal::LSP
  # Only the reader touches the input stream. The dispatch fiber owns the
  # lookahead and all workspace state. Input can invalidate a request but
  # cannot mutate the view until its stack has unwound.
  class Inbox
    private alias Entry = Message | Exception
    private LIMIT = 64
    @incoming = Channel(Entry).new(LIMIT)
    @pending = Deque(Entry).new
    @owner = Fiber.current
    @foreground : Message?
    @burst_uri : String?
    @burst_until = Time.instant
    # Remain below the default diagnostics debounce. A wall-clock deadline
    # includes time spent applying the edit and serving earlier messages.
    private SETTLE_WINDOW = 120.milliseconds

    def initialize(transport : Transport, @canonical : String -> String = ->(path : String) { path })
      spawn(name: "opal-reader") do
        begin
          while body = transport.read
            begin
              msg = Message.parse(body)
              @incoming.send(msg)
              break if msg.notification? && msg.method == "exit"
            rescue ex : ResponseError
              @incoming.send(ex)
            end
          end
        rescue ex
          @incoming.send(ex)
        ensure
          @incoming.close
        end
      end
    end

    private def fill : Nil
      while @pending.size < LIMIT
        select
        when entry = @incoming.receive?
          break unless entry
          @pending << entry
        else
          break
        end
      end
    end

    def receive : Message | ResponseError | Nil
      entry = @pending.shift? || @incoming.receive?
      case entry
      when Message
        if entry.notification? && entry.method == "textDocument/didChange"
          fill
          merge_changes(entry)
        end
        entry
      when ResponseError
        entry
      when Exception
        raise entry
      end
    end

    private def uri(msg : Message) : String?
      msg.params.as_h?.try(&.["textDocument"]?).try(&.as_h?).try(&.["uri"]?).try(&.as_s?)
    end

    private def same_document?(msg : Message, path : String) : Bool
      other = uri(msg) || return false
      other == path || @canonical.call(other) == path
    end

    private def valid_edits?(edits : Array(JSON::Any)) : Bool
      edits.all? do |edit|
        fields = edit.as_h? || next false
        next false unless fields["text"]?.try(&.as_s?)
        range = fields["range"]? || next true
        %w(start end).all? do |key|
          pos = range.as_h?.try(&.[key]?).try(&.as_h?) || next false
          %w(line character).all? do |axis|
            n = pos[axis]?.try(&.as_i64?)
            n && 0 <= n <= UInt32::MAX
          end
        end
      end
    end

    # Ranges in each change are relative to the preceding change. VFS
    # applies this exact sequence, then updates derived state once. Never
    # cross a request, another document, lifecycle event or malformed edit.
    private def merge_changes(first : Message) : Nil
      return unless @pending.first?.is_a?(Message)
      path = uri(first) || return
      doc = first.params["textDocument"]
      version = doc["version"]?.try(&.as_i64?) || return
      changes = first.params["contentChanges"]?.try(&.as_a?) || return
      return unless valid_edits?(changes)
      while (msg = @pending.first?).is_a?(Message)
        break unless msg.notification? && msg.method == "textDocument/didChange" && uri(msg) == path
        next_doc = msg.params["textDocument"]
        newer = next_doc["version"]?.try(&.as_i64?) || break
        break unless newer > version
        edits = msg.params["contentChanges"]?.try(&.as_a?) || break
        break unless valid_edits?(edits)
        # A full replacement discards all earlier ranges in this batch.
        edits.each do |edit|
          changes.clear unless edit["range"]?
          changes << edit
        end
        doc.as_h["version"] = next_doc["version"]
        version = newer
        @pending.shift
      end
    end

    # Only supersede position-sensitive reads. Keep ordered barriers such
    # as selectionRange, formatting and edits on their original revision.
    private REFRESH     = %w(textDocument/inlayHint textDocument/semanticTokens/full textDocument/semanticTokens/range textDocument/documentSymbol)
    private INTERACTIVE = %w(textDocument/completion textDocument/signatureHelp textDocument/hover textDocument/definition textDocument/declaration textDocument/typeDefinition textDocument/documentHighlight textDocument/implementation)

    private def replaceable?(msg : Message) : Bool
      msg.request? && (REFRESH.includes?(msg.method) || INTERACTIVE.includes?(msg.method))
    end

    # A completion and hints for one keystroke often arrive together.
    # Wait once per burst, across these siblings, but release the dispatcher
    # as soon as an edit, cancellation, barrier or unrelated request arrives.
    private def settle_burst(msg : Message) : Nil
      path = @burst_uri
      return unless path && path == uri(msg) && Time.instant < @burst_until
      while @pending.size < LIMIT
        break unless @pending.all? { |m| m.is_a?(Message) && replaceable?(m) && same_document?(m, path) }
        remaining = @burst_until - Time.instant
        break unless remaining > Time::Span.zero
        select
        when entry = @incoming.receive?
          break unless entry
          @pending << entry
        when timeout(remaining)
          break
        end
      end
    end

    def foreground(msg : Message, &)
      # A workspace query is an ordering barrier across documents. Only
      # an explicit cancellation may supersede it, never a later prefix.
      return yield unless replaceable?(msg) || msg.method == "workspace/symbol"
      @foreground = msg
      begin
        fill
        settle_burst(msg)
        @burst_uri = nil
        check_pending(msg)
        result = yield
        check_pending(msg)
        result
      ensure
        @foreground = nil
      end
    end

    # Called at throttled declaration boundaries or after collecting all
    # symbol candidates. Never yield from an inference or summary checkpoint.
    def foreground_checkpoint : Nil
      return unless @owner.same?(Fiber.current)
      if msg = @foreground
        Fiber.yield
        check_pending(msg)
      end
    end

    private def check_pending(msg : Message) : Nil
      fill
      return if @pending.empty?
      path = uri(msg)
      stale = false
      @pending.each do |entry|
        next unless entry.is_a?(Message) && entry.notification?
        case entry.method
        when "$/cancelRequest"
          if entry.params.as_h?.try(&.["id"]?).try(&.raw) == msg.id
            raise ResponseError.new(ErrorCode::RequestCancelled, "cancelled")
          end
        when "textDocument/didChange", "textDocument/didClose"
          stale = true if path && same_document?(entry, path)
        end
      end
      if stale
        @burst_uri = path
        @burst_until = Time.instant + SETTLE_WINDOW
        raise ResponseError.new(ErrorCode::ContentModified, "document changed during #{msg.method}")
      end
    end
  end
end
