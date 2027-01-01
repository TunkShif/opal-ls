require "./server"
require "../compiler"

module Opal::LSP
  class Server
    NATIVE_DIAG_SLICE      = 50.milliseconds
    NATIVE_DIAG_MAX_SLICES = 40

    # Retain only the last published URI so aliases and closed files clear.
    @published_uris = {} of String => String
    # Staleness guards for debounced/cooperative native diagnostic runs.
    @native_diag_gen = Hash(FileId, UInt64).new(0_u64)
    @program_diag_gen = 0_u64
    # A burst of opens or a program edit can enqueue every overlay at once.
    # Keep only the latest deadline per file and let one worker share the
    # cooperative time budget across the entire queue.
    @pending_diagnostics = {} of FileId => Time::Instant
    @diagnostic_worker = false

    def native_diagnostics_busy? : Bool
      @diagnostic_worker
    end

    private def native_diagnostics_enabled? : Bool
      @settings.bool("diagnostics.enabled")
    end

    private def native_diagnostic_options : IDE::DiagnosticsOptions
      disabled = @settings.strings?("diagnostics.disabledRules").try(&.to_set) || Set(String).new
      IDE::DiagnosticsOptions.new(enabled: native_diagnostics_enabled?, disabled_rules: disabled)
    end

    private def stop_native_diagnostics : Nil
      @program_diag_gen += 1
      @native_diag_gen.clear
      @pending_diagnostics.clear
    end

    private def diag_file_key(file_or_uri : String) : String
      path = file_or_uri.starts_with?("file://") ? (VFS.path_for(file_or_uri) || file_or_uri) : file_or_uri
      File.realpath(path) rescue path
    end

    # Schedules a debounced, cooperatively cancellable native diagnostic pass
    # for open overlay *state*. When `diagnostics.debounceMs <= 0`, runs
    # immediately for deterministic testing while still honoring staleness and
    # cooperative guards.
    private def schedule_native_diagnostics(state : FileState) : Nil
      return unless @state.initialized? && native_diagnostics_enabled?
      return if indexes.empty?

      # A still-open buffer can outlive its workspace folder. The fallback
      # index serves navigation, but cannot publish for an unowned document.
      if (path = VFS.path_for(state.uri)) && !owner_index(path)
        clear_native_diagnostics_for(state.id, state.uri)
        return
      end

      file_id = state.id
      uri = state.uri
      doc_rev = state.revision
      doc_ver = state.version
      file_gen = (@native_diag_gen[file_id] = (@native_diag_gen[file_id]? || 0_u64) + 1_u64)
      prog_gen = @program_diag_gen
      debounce = @settings.int("diagnostics.debounceMs").milliseconds

      if debounce <= Time::Span::ZERO
        run_native_diagnostics_for(file_id, uri, doc_rev, doc_ver, file_gen, prog_gen)
        return
      end

      @pending_diagnostics.delete(file_id)
      @pending_diagnostics[file_id] = Time.instant + debounce
      return if @diagnostic_worker
      @diagnostic_worker = true
      spawn(name: "opal-native-diag") do
        begin
          drain_diagnostics
        ensure
          @diagnostic_worker = false
        end
      end
    end

    private def drain_diagnostics : Nil
      while entry = @pending_diagnostics.first?
        file, deadline = entry
        remaining = deadline - Time.instant
        if remaining > Time::Span::ZERO
          sleep Math.min(remaining, NATIVE_DIAG_SLICE)
          next
        end
        # Let foreground requests and cancellable searches run first. Bound
        # the delay for clients sending a steady stream of requests.
        if remaining > -1.second && (!@jobs.empty? || Time.instant - @last_activity < 15.milliseconds)
          sleep 15.milliseconds
          next
        end
        @pending_diagnostics.delete(file)
        state = vfs.file_by_id?(file) || next
        begin
          run_native_diagnostics_for(file, state.uri, state.revision, state.version,
            @native_diag_gen[file], @program_diag_gen)
        rescue ex
          Log.error(exception: ex) { "native diagnostics failed for #{state.uri}" }
        end
        # Timers and input must get a turn even for many short passes.
        Fiber.yield
      end
    end

    private def native_diag_stale?(file_id : FileId, uri : String, doc_rev : UInt64, doc_ver : Int64?, file_gen : UInt64, prog_gen : UInt64) : Bool
      return true unless @state.initialized? && native_diagnostics_enabled?
      return true if @native_diag_gen[file_id]? != file_gen || @program_diag_gen != prog_gen
      cur = vfs.file?(uri)
      return true unless cur && cur.overlay? && cur.revision == doc_rev && cur.version == doc_ver
      false
    end

    private def run_native_diagnostics_for(
      file_id : FileId,
      uri : String,
      doc_rev : UInt64,
      doc_ver : Int64?,
      file_gen : UInt64,
      prog_gen : UInt64,
    ) : Nil
      return if native_diag_stale?(file_id, uri, doc_rev, doc_ver, file_gen, prog_gen)
      cur = vfs.file?(uri) || return
      options = native_diagnostic_options

      result : IDE::DiagnosticsResult? = nil
      NATIVE_DIAG_MAX_SLICES.times do
        return if native_diag_stale?(file_id, uri, doc_rev, doc_ver, file_gen, prog_gen)
        Cooperative.arm(NATIVE_DIAG_SLICE) do
          native_diag_stale?(file_id, uri, doc_rev, doc_ver, file_gen, prog_gen)
        end
        begin
          result = @session.diagnostics(cur, options: options)
          break
        rescue Cooperative::Abort
          return if native_diag_stale?(file_id, uri, doc_rev, doc_ver, file_gen, prog_gen)
          Fiber.yield
        ensure
          Cooperative.disarm
        end
      end
      res = result || return
      # Final staleness check right before publication.
      return if native_diag_stale?(file_id, uri, doc_rev, doc_ver, file_gen, prog_gen)

      client_uri = vfs.client_uri(cur.id)
      key = diag_file_key(cur.uri)
      diags = res.diagnostics.map { |d| native_diagnostic_json(d, cur) }

      publish_native(key, client_uri, diags, doc_ver)
    end

    private def clear_native_diagnostics_for(file_id : FileId, uri : String) : Nil
      @pending_diagnostics.delete(file_id)
      @native_diag_gen[file_id] = (@native_diag_gen[file_id]? || 0_u64) + 1_u64
      key = diag_file_key(uri)
      publish_native(key, vfs.client_uri(file_id), [] of Diagnostic)
    end

    # A body-only change can affect an untouched caller. Scheduling the
    # caller bumps its generation even when its document version is unchanged.
    private def schedule_updated_diagnostics(update : IDE::UpdateResult) : Nil
      if update.decls_changed || update.def_changes
        reschedule_open_native_diagnostics
        return
      end
      update.state.try { |state| schedule_native_diagnostics(state) }
      update.affected_diagnostics.each do |file|
        if (reader = vfs.file_by_id?(file)) && reader.overlay?
          schedule_native_diagnostics(reader)
        end
      end
    end

    # Bumps program generation and re-evaluates all open overlays (or clears
    # all published native diagnostics when `diagnostics.enabled` is false).
    private def reschedule_open_native_diagnostics : Nil
      @pending_diagnostics.clear
      @program_diag_gen += 1
      unless native_diagnostics_enabled?
        @published_uris.keys.each do |key|
          uri = @published_uris[key]
          publish_native(key, uri, [] of Diagnostic)
        end
        return
      end
      return unless @state.initialized? && !indexes.empty?
      vfs.each_open_id do |id|
        if state = vfs.file_by_id?(id)
          schedule_native_diagnostics(state)
        end
      end
    end

    private def publish_native(key : String, uri : String, diagnostics : Array(Diagnostic), version : Int64? = nil) : Nil
      old = @published_uris.delete(key)
      if old && old != uri
        @transport.write(JsonRpc.notification("textDocument/publishDiagnostics", PublishDiagnosticsParams.new(old, [] of Diagnostic)))
      end
      if diagnostics.empty?
        return unless old == uri
      else
        @published_uris[key] = uri
      end
      @transport.write(JsonRpc.notification("textDocument/publishDiagnostics", PublishDiagnosticsParams.new(uri, diagnostics, version: version)))
    end

    private def native_diagnostic_json(d : IDE::Diagnostic, state : FileState) : Diagnostic
      related = d.related.compact_map do |r|
        li = r.file == state.id ? state.line_index : vfs.line_index_for(r.file)
        next unless li
        DiagnosticRelatedInformation.new(Location.new(vfs.client_uri(r.file), range_json(li, r.range)), r.message)
      end
      tags = d.tags.empty? ? nil : d.tags.map(&.value)
      Diagnostic.new(
        range: range_json(state, d.range),
        severity: d.severity.value,
        source: "opal",
        message: d.message,
        related_information: related,
        code: d.code,
        tags: tags,
      )
    end
  end
end
