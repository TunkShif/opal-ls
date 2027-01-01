require "./server"
require "../compiler"

module Opal::LSP
  class Server
    NATIVE_DIAG_SLICE = 50.milliseconds

    # Retry an indivisible cold map or large body with more time only
    # when the preceding slice could not commit a single check.
    private class DiagnosticWork
      getter deadline : Time::Instant
      property local_scan : IDE::Diagnostics?
      property local : IDE::DiagnosticsResult?
      property scan : IDE::Diagnostics?
      property stalls = 0
      property published = false

      getter state : FileState
      getter generation : UInt64
      getter program : UInt64

      def initialize(@deadline, @state, @generation, @program)
      end

      def progress : Int32
        (@local_scan.try(&.completed_checks) || 0) + (@scan.try(&.completed_checks) || 0)
      end
    end

    property diagnostic_slice = NATIVE_DIAG_SLICE
    property diagnostic_interval = Cooperative::INTERVAL
    getter diagnostic_aborts = 0_i64
    getter diagnostic_stalls = 0_i64

    # Retain only the last published URI so aliases and closed files clear.
    @published_uris = {} of String => String
    @published_syntax = Set(String).new
    # Staleness guards for debounced/cooperative native diagnostic runs.
    @native_diag_gen = Hash(FileId, UInt64).new(0_u64)
    @program_diag_gen = 0_u64
    # A burst of opens or a program edit can enqueue every overlay at once.
    # Keep only the latest deadline per file and let one worker share the
    # cooperative time budget across the entire queue.
    @pending_diagnostics = {} of FileId => DiagnosticWork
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
      @native_diag_gen[file_id] = @native_diag_gen[file_id] + 1_u64
      debounce = @settings.int("diagnostics.debounceMs").milliseconds
      work = DiagnosticWork.new(Time.instant + debounce, state, @native_diag_gen[file_id], @program_diag_gen)
      @pending_diagnostics.delete(file_id)
      # Replace a published syntax error before another foreground request
      # can force a cold map. Reuse the bounded local scan after debounce.
      if !@published_syntax.empty? && !state.tree.has_error? && @published_syntax.includes?(diag_file_key(state.uri))
        return if run_native_diagnostics_for(work, local_only: true)
      end
      if debounce <= Time::Span::ZERO
        return if run_native_diagnostics_for(work)
      end
      @pending_diagnostics[file_id] = work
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
      until @pending_diagnostics.empty?
        now = Time.instant
        file, work = @pending_diagnostics.find { |_, w| w.deadline <= now } || @pending_diagnostics.min_by { |_, w| w.deadline }
        remaining = work.deadline - now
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
        begin
          # Reinsert at the tail only after the solver stack has unwound.
          unless run_native_diagnostics_for(work)
            @pending_diagnostics[file] = work
            sleep 1.millisecond if @pending_diagnostics.size == 1
          end
        rescue ex
          Log.error(exception: ex) { "native diagnostics failed for #{work.state.uri}" }
        end
        # Timers and input must get a turn even for many short passes.
        Fiber.yield
      end
    end

    private def native_diag_stale?(work : DiagnosticWork) : Bool
      return true unless @state.initialized? && native_diagnostics_enabled?
      state = work.state
      return true if @native_diag_gen[state.id]? != work.generation || @program_diag_gen != work.program
      cur = vfs.file?(state.uri)
      !cur || !cur.overlay? || cur.revision != state.revision || cur.version != state.version
    end

    # True when complete or superseded. Never yield while a solver is active.
    private def run_native_diagnostics_for(work : DiagnosticWork, *, local_only : Bool = false) : Bool
      state = work.state
      stale = -> { native_diag_stale?(work) }
      return true if stale.call
      options = native_diagnostic_options
      before = work.progress
      result = nil
      begin
        unless work.local
          Cooperative.arm(NATIVE_DIAG_SLICE * (1 << work.stalls), &stale)
          local_scan = work.local_scan ||= @session.diagnostic_scan(state, options: options.copy_with(max_tier: 1))
          work.local = local_scan.run
          work.stalls = 0
        end
        unless local_only
          Cooperative.arm(@diagnostic_slice * (1 << work.stalls), interval: @diagnostic_interval, &stale)
          Cooperative.checkpoint
          scan = work.scan ||= @session.diagnostic_scan(state, options: options, semantic_only: true)
          result = scan.run
        end
      rescue Cooperative::Abort
        @diagnostic_aborts += 1
        if work.progress == before
          @diagnostic_stalls += 1
          work.stalls = Math.min(work.stalls + 1, 5)
        else
          work.stalls = 0
        end
      ensure
        Cooperative.disarm
      end
      return true if stale.call
      local = work.local || return false
      if semantic = result
        return true if work.published && semantic.diagnostics.empty?
        findings = local.diagnostics + semantic.diagnostics
        findings.sort_by! { |d| {d.range.start, d.range.end, d.code, d.message} }
      else
        return false if work.published
        findings = local.diagnostics
        work.published = true
      end
      diags = findings.map { |d| native_diagnostic_json(d, state) }
      publish_native(diag_file_key(state.uri), vfs.client_uri(state.id), diags, state.version)
      !result.nil?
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
      @published_syntax.delete(key)
      @published_syntax << key if diagnostics.any? { |d| d.code == IDE::Diagnostics::RULE_SYNTAX_ERROR }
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
