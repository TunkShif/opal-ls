require "log"
require "./transport"
require "./inbox"
require "./json_rpc"
require "./job"
require "./progress"
require "./settings"
require "../ide/session"
require "../version"
require "../cache"
require "../compiler/project_detect"
require "../platform/memory"
require "../runtime/phase_timer"

module Opal::LSP
  Log = ::Log.for("opal.lsp")

  # A request answered later from another fiber (it waits on a
  # subprocess). The handler captures what it needs from server state
  # before returning; the block must not read mutable server state.
  class Deferred
    getter block : Proc(JSON::Any)

    def initialize(&@block : -> JSON::Any)
    end
  end

  # Language server main loop.
  #
  # Messages are handled in arrival order on one fiber, so VFS mutations
  # and the requests that follow them are naturally ordered. Long requests
  # (`JOB_METHODS`) run as `Job`s on their own fibers and yield at
  # checkpoints; everything stays on one thread, so the dispatcher only
  # runs between those checkpoints. An edit cancels jobs that read the
  # edited file; `$/cancelRequest` cancels by id.
  class Server
    enum State
      Uninitialized
      Initialized
      ShuttingDown
      Exited
    end

    getter state = State::Uninitialized
    getter session = IDE::Session.new
    getter encoding = PositionEncoding::UTF16
    # Process exit code once `exit` arrives: 0 after shutdown, else 1.
    getter exit_code : Int32? = nil
    # Overridable for tests: builds the project for a workspace root.
    property project_factory : Proc(String, Workspace::Project)?

    private def crystal_path : String
      @settings.string?("compiler.path") || ENV["CRYSTAL"]? || "crystal"
    end

    # Explicit `compiler.entries` paths for *dir*, if the setting applies to
    # it: always on the primary root, and on other workspace roots where at
    # least one configured file exists.
    private def configured_entries_for(dir : String) : Array(String)?
      return nil unless (i = @roots.index(dir)) && (list = @settings.strings?("compiler.entries"))
      full = list.map { |e| File.expand_path(e, dir) }
      (i == 0 || full.any? { |e| File.file?(e) }) ? full : nil
    end

    @refresh_id = 0

    # Asks the client to re-request inlay hints and semantic tokens
    # (when it advertised support); their answers depend on the index.
    private def refresh_views(only : Array(String)? = nil) : Nil
      {"inlayHint" => "workspace/inlayHint/refresh", "semanticTokens" => "workspace/semanticTokens/refresh"}.each do |cap, method|
        next if only && !only.includes?(cap)
        next unless @client_capabilities.dig?("workspace", cap, "refreshSupport").try(&.as_bool?)
        @refresh_id += 1
        @transport.write(JsonRpc.request("opal-refresh-#{@refresh_id}", method))
      end
    end

    property index_workers : Int32? = nil
    getter settings = Settings.new
    # What the host allows, on top of the settings: embedders and specs
    # get neither the persistent cache nor the warm-up unless they ask;
    # `opal lsp` allows both (`--no-cache` disallows the cache).
    property cache_allowed = false
    property warmup_allowed = false
    @warned_capped_roots = Set(String).new
    @warned_entry_roots = Set(String).new

    def initialize(@transport : Transport)
    end

    def vfs : VFS
      @session.vfs
    end

    # One index per workspace root, in root order; the first is the
    # primary one (`Server#index` outside a request).
    def indexes : Array(Workspace::Index)
      @session.indexes
    end

    # The index the current request is answered from (`#with_index`),
    # else the primary one.
    def index : Workspace::Index
      @session.index? || raise ResponseError.new(ErrorCode::ServerNotInitialized, "workspace not indexed")
    end

    def primary_index : Workspace::Index
      @session.primary_index? || raise ResponseError.new(ErrorCode::ServerNotInitialized, "workspace not indexed")
    end

    # Runs the block with *idx* as `#index` on this fiber.
    def with_index(idx : Workspace::Index, & : -> T) : T forall T
      @session.with_index(idx) { yield }
    end

    # The index whose root holds *path* (longest root: a nested folder
    # wins over its parent).
    def owner_index(path : String) : Workspace::Index?
      @session.owner_index(path)
    end

    # The index that answers for *file*: its root's, else the last used
    # one when it has the file, else the first that has it, else the
    # primary one.
    def index_for(file : FileId) : Workspace::Index
      @session.index_for(file)
    end

    # Indexes to update when *file* changes: its root's and every index
    # that has it (the primary one for a file nobody has yet).
    private def indexes_touching(file : FileId) : Array(Workspace::Index)
      @session.indexes_touching(file)
    end

    @inbox : Inbox?

    def run : Int32
      inbox = @inbox = Inbox.new(@transport, ->(path : String) { vfs.canonical_uri(path) })
      while @state != State::Exited
        entry = inbox.receive || break
        if entry.is_a?(ResponseError)
          @transport.write(JsonRpc.error(nil, entry.code, entry.message || ""))
        else
          dispatch(entry)
        end
      end
      @exit_code || 1
    ensure
      @inbox = nil
    end

    # Pending server-to-client request waiters (e.g. `window/workDoneProgress/create`).
    @pending_requests = {} of RequestId => Channel(Bool)

    def dispatch(body : String) : Nil
      msg = begin
        Message.parse(body)
      rescue ex : ResponseError
        @transport.write(JsonRpc.error(nil, ex.code, ex.message || ""))
        return
      end
      dispatch(msg)
    end

    private def dispatch(msg : Message) : Nil
      if msg.response?
        if (id = msg.id) && (ch = @pending_requests.delete(id))
          ch.send(msg.error.nil?)
        end
        return
      end
      touch_activity unless msg.method == "opal/memoryStats" || msg.method == "opal/perfStats"
      canonicalize(msg)

      if msg.request?
        handle_request(msg)
      else
        handle_notification(msg)
      end
    end

    # Document URIs of *msg* under the names the server uses (see
    # `VFS#canonical_uri`), so code that reads paths from params agrees
    # with the interned ids. A document referenced through a symlink into a
    # root is aliased to its name under that root first.
    private def canonicalize(msg : Message) : Nil
      doc = msg.params.as_h?.try(&.["textDocument"]?).try(&.as_h?) || return
      uri = doc["uri"]?.try(&.as_s?) || return
      @session.alias_document(uri)
      vfs.remember_client_uri(uri) if msg.method == "textDocument/didOpen"
      canonical = vfs.canonical_uri(uri)
      doc["uri"] = JSON::Any.new(canonical) unless canonical == uri
    end

    # Requests that may search the whole program.
    JOB_METHODS = %w(textDocument/references textDocument/rename callHierarchy/incomingCalls)

    # Running jobs by request id.
    @jobs = {} of RequestId => Job

    def jobs_running : Int32
      @jobs.size
    end

    private def handle_request(msg : Message) : Nil
      id = msg.id
      method = msg.method.not_nil!
      if JOB_METHODS.includes?(method) && @state.initialized? && id
        start_job(id, method, msg.params)
        return
      end
      meta = method == "opal/memoryStats" || method == "opal/perfStats"
      phases = meta ? nil : PhaseTimer::Phases.new
      started = Time.instant
      result = if p = phases
                 PhaseTimer.track(p) do
                   if (inbox = @inbox) && @state.initialized?
                     inbox.foreground(msg) { request(method, msg.params) }
                   else
                     request(method, msg.params)
                   end
                 end
               else
                 request(method, msg.params)
               end
      if result.is_a?(Deferred)
        spawn(name: "opal-deferred") { finish_deferred(id, method, result, started, phases || PhaseTimer::Phases.new) }
      else
        record_request_timing(method, started.elapsed, phases) unless meta
        @transport.write(JsonRpc.response(id, result))
      end
    rescue ex : ResponseError
      @transport.write(JsonRpc.error(id, ex.code, ex.message || ""))
    rescue ex
      Log.error(exception: ex) { "request #{method} failed" }
      @transport.write(JsonRpc.error(id, ErrorCode::InternalError, ex.message || ex.class.name))
    end

    # Seconds per request kind (`budgets.*`; 0 disables).
    private def budget_for(method : String) : Time::Span?
      secs = @settings.float("budgets.#{method.split('/').last}")
      secs <= 0 ? nil : secs.seconds
    end

    private def start_job(id : RequestId, method : String, params : JSON::Any) : Nil
      job = Job.new(id, method)
      job.deadline = budget_for(method).try { |b| job.started + b }
      @jobs[id] = job
      spawn(name: "opal-job") do
        phases = PhaseTimer::Phases.new
        begin
          result = PhaseTimer.track(phases) do
            r = job.run { request(method, params) }
            r.is_a?(Deferred) ? r.block.call : r
          end
          @transport.write(JsonRpc.response(id, result)) unless job.cancelled? && request_cancelled?(job)
        rescue ex : ResponseError
          @transport.write(JsonRpc.error(id, ex.code, ex.message || ""))
        rescue ex
          Log.error(exception: ex) { "request #{method} failed" }
          @transport.write(JsonRpc.error(id, ErrorCode::InternalError, ex.message || ex.class.name))
        ensure
          @jobs.delete(id)
          # A search parses many files; their freed trees stay in malloc
          # arenas otherwise (`Memory`).
          Opal::Memory.trim if @jobs.empty?
          elapsed = Time.instant - job.started
          record_request_timing(method, elapsed, phases)
          Log.debug { "job #{method} #{id}: #{elapsed.total_milliseconds.round}ms#{job.cancelled? ? " (cancelled)" : ""}" }
        end
      end
    end

    # A job cancelled after its last checkpoint finished anyway; the
    # client asked for an error, so send that.
    private def request_cancelled?(job : Job) : Bool
      begin
        job.checkpoint
        false
      rescue ex : ResponseError
        @transport.write(JsonRpc.error(job.id, ex.code, ex.message || ""))
        true
      end
    end

    # Cancels jobs that read *file* (its contents changed under them).
    private def cancel_jobs_reading(file : FileId) : Nil
      @jobs.each_value do |j|
        # Rename may already have collected an edit through a cached
        # summary without reading its dependency as a search candidate.
        next unless j.read?(file) || j.method == "textDocument/rename"
        j.cancel(ErrorCode::ContentModified, "#{vfs.uri(file).split('/').last} changed during #{j.method.split('/').last}")
      end
    end

    # A file's text changed: jobs that read it are stale; a declaration
    # change rebuilds the DefMaps every job works with, and an in-place def
    # change updates live DefMap members underneath running jobs, so all are
    # cancelled. Only a full rebuild restarts background warm-up.
    private def edited(
      file : FileId,
      decls_changed : Bool,
      *,
      cancel_all_jobs : Bool = decls_changed,
      trigger : WarmupRestartTrigger = WarmupRestartTrigger::DeclsChanged,
      reason : String? = nil,
      detail : String? = nil,
    ) : Nil
      if decls_changed
        path = VFS.path_for(vfs.uri(file)) || vfs.uri(file)
        warmup_restart(trigger, file: path, reason: reason, detail: detail)
      end
      return if @jobs.empty?
      if cancel_all_jobs
        @jobs.each_value { |j| j.cancel(ErrorCode::ContentModified, "declarations changed during #{j.method.split('/').last}") }
      else
        cancel_jobs_reading(file)
      end
    end

    private def cancel_request(params : JSON::Any) : Nil
      raw = params["id"]?.try(&.raw)
      id = case raw
           when Int64  then raw
           when String then raw
           end
      return unless id
      @jobs[id]?.try(&.cancel(ErrorCode::RequestCancelled, "cancelled"))
    end

    private def finish_deferred(
      id : RequestId?,
      method : String,
      deferred : Deferred,
      started : Time::Instant = Time.instant,
      phases : PhaseTimer::Phases = PhaseTimer::Phases.new,
    ) : Nil
      result = PhaseTimer.track(phases) { deferred.block.call }
      record_request_timing(method, started.elapsed, phases)
      @transport.write(JsonRpc.response(id, result))
    rescue ex : ResponseError
      @transport.write(JsonRpc.error(id, ex.code, ex.message || ""))
    rescue ex
      Log.error(exception: ex) { "request #{method} failed" }
      @transport.write(JsonRpc.error(id, ErrorCode::InternalError, ex.message || ex.class.name))
    end

    private def request(method : String, params : JSON::Any)
      if @state.uninitialized? && method != "initialize"
        raise ResponseError.new(ErrorCode::ServerNotInitialized, "server not initialized")
      end
      if @state.shutting_down?
        raise ResponseError.new(ErrorCode::InvalidRequest, "server is shutting down")
      end

      case method
      when "initialize"       then initialize_request(params)
      when "shutdown"         then @state = State::ShuttingDown; stop_native_diagnostics; @warmup_generation += 1; end_all_progress; indexes.each(&.flush_cache); nil
      when "opal/syntaxTree"  then syntax_tree(params)
      when "opal/expandMacro" then expand_macro(params)
      when "opal/clearCache"  then clear_cache(params)
      when "opal/memoryStats" then memory_stats(params)
      when "opal/perfStats"   then perf_stats(params)
      else
        idx = request_index(method, params)
        idx ? with_index(idx) { feature_request(method, params) } : feature_request(method, params)
      end
    end

    # The index for a request on a document (or a hierarchy item); nil
    # for workspace-wide requests.
    private def request_index(method : String, params : JSON::Any) : Workspace::Index?
      return indexes.first? if indexes.size <= 1
      file = if method.starts_with?("typeHierarchy/") && (f = params.dig?("item", "data", "file").try(&.as_i64?))
               FileId.new(f.to_u32)
             elsif uri = params.dig?("textDocument", "uri").try(&.as_s?) || params.dig?("item", "uri").try(&.as_s?)
               vfs.id_for(uri)
             end
      return nil unless file
      idx = @session.index_for(file)
      @session.remember_last_index(file, idx)
      idx
    end

    private def handle_notification(msg : Message) : Nil
      method = msg.method.not_nil!
      params = msg.params
      case method
      when "exit"
        @exit_code = @state.shutting_down? ? 0 : 1
        @state = State::Exited
        return
      end
      return if @state.uninitialized? || @state.shutting_down?

      case method
      when "initialized"                         then load_index; start_warmup
      when "textDocument/didOpen"                then did_open(params)
      when "textDocument/didChange"              then did_change(params)
      when "textDocument/didClose"               then did_close(params)
      when "workspace/didChangeWatchedFiles"     then did_change_watched(params)
      when "workspace/didChangeConfiguration"    then did_change_configuration(params)
      when "workspace/didChangeWorkspaceFolders" then did_change_folders(params)
      when "$/cancelRequest"                     then cancel_request(params)
      when "$/setTrace"                          then nil
      else
        Log.debug { "ignored notification #{method}" }
      end
    rescue ex
      Log.error(exception: ex) { "notification #{method} failed" }
    end

    # -- lifecycle ----------------------------------------------------------

    private def initialize_request(params : JSON::Any)
      raise ResponseError.new(ErrorCode::InvalidRequest, "already initialized") unless @state.uninitialized?

      offered = params.dig?("capabilities", "general", "positionEncodings").try(&.as_a?) || [] of JSON::Any
      encodings = offered.compact_map { |e| e.as_s?.try { |s| PositionEncoding.from_lsp?(s) } }
      # Byte offsets are native for us; prefer them, then utf-32, else utf-16.
      @encoding = [PositionEncoding::UTF8, PositionEncoding::UTF32].find { |e| encodings.includes?(e) } || PositionEncoding::UTF16
      @folders = client_roots(params)
      @roots = roots_of(@folders)
      @client_capabilities = params["capabilities"]? || @client_capabilities
      @settings.apply(params["initializationOptions"]?)
      @state = State::Initialized

      {
        capabilities: {
          positionEncoding: @encoding.to_lsp,
          textDocumentSync: {
            openClose: true,
            change:    2, # incremental
            save:      {includeText: false},
          },
          workspace: {
            workspaceFolders: {supported: true, changeNotifications: true},
          },
        }.merge(feature_capabilities),
        serverInfo: {name: "opal", version: VERSION},
      }
    end

    # Project roots of the workspace folders, primary first.
    getter roots = [] of String
    @client_capabilities = JSON::Any.new({} of String => JSON::Any)

    # The client's workspace folders (paths), in order.
    @folders = [] of String

    # Project roots of the client's workspace folders (else `rootUri`):
    # each folder, or the project containing it when the folder is a
    # directory inside a project (no `shard.yml` of its own). Folders of
    # one project share its root.
    private def roots_of(folders : Array(String)) : Array(String)
      folders.map { |r| project_root(r) }.uniq
    end

    private def project_root(dir : String) : String
      return dir if File.file?(File.join(dir, "shard.yml"))
      Workspace::Project.find_root(File.join(dir, "x")) || dir
    end

    private def client_roots(params : JSON::Any) : Array(String)
      if folders = params["workspaceFolders"]?.try(&.as_a?)
        roots = folders.compact_map { |f| f["uri"]?.try(&.as_s?).try { |u| VFS.path_for(u) } }
        return roots unless roots.empty?
      end
      [params["rootUri"]?.try(&.as_s?).try { |u| VFS.path_for(u) } ||
        params["rootPath"]?.try(&.as_s?) || Dir.current]
    end

    # Indexes every root. Runs synchronously on `initialized`: requests
    # queue behind it, which keeps every answer consistent with a complete
    # index (stdlib + workspace takes well under a second).
    @loaded = false

    private def load_index(token : ProgressToken? = nil) : Nil
      return unless indexes.empty?
      @loaded = true
      progress = start_progress("Indexing workspace", token: token, await_create: false)
      begin
        @roots.each { |r| add_root(r, progress) }
      ensure
        progress.try(&.finish)
      end
    end

    # `workspace/didChangeWorkspaceFolders`: index the roots that appear
    # (like at startup: requests wait), drop those that no folder maps to
    # any more. The primary root stays first while it remains.
    private def did_change_folders(params : JSON::Any) : Nil
      event = params["event"]
      paths = ->(key : String) do
        (event[key]?.try(&.as_a?) || [] of JSON::Any).compact_map { |f| f["uri"]?.try(&.as_s?).try { |u| VFS.path_for(u) } }
      end
      removed = paths.call("removed").map { |p| p.rchop('/') }
      @folders.reject! { |f| removed.includes?(f.rchop('/')) }
      paths.call("added").each { |p| @folders << p unless @folders.includes?(p) }
      new_roots = roots_of(@folders)
      # Without folders the last root stays: files still need an index.
      new_roots = @roots.first(1) if new_roots.empty?
      gone = @roots - new_roots
      fresh = new_roots - @roots
      return if gone.empty? && fresh.empty?
      @roots = new_roots
      return unless @loaded # not indexed yet: `initialized` will
      gone.each { |r| remove_root(r) }
      unless fresh.empty?
        progress = start_progress("Indexing workspace", await_create: false)
        begin
          fresh.each do |r|
            add_root(r, progress)
          end
        ensure
          progress.try(&.finish)
        end
      end
      # Keep the indexes in root order (the primary one first).
      @session.sort_roots!(@roots)
      reschedule_open_native_diagnostics
      warmup_restart(WarmupRestartTrigger::Folders) unless fresh.empty?
    end

    # Drops a root's index, its typings and its diagnostics.
    private def remove_root(root : String) : Nil
      @session.remove_root(root) || return
      # A job on the dropped index answers from stale views.
      @jobs.each_value { |j| j.cancel(ErrorCode::ContentModified, "workspace folder removed during #{j.method.split('/').last}") }
      @warned_capped_roots.delete(root)
      @warned_entry_roots.delete(root)
      Log.info { "removed root #{root}" }
    end

    # Indexes one root. Library files another index has already parsed
    # are reused (`Index#seed`).
    private def add_root(root : String, progress : ProgressHandle? = nil) : Workspace::Index
      prefix = @roots.size > 1 ? "#{File.basename(root)}: " : ""
      on_file = progress ? ->(n : Int32) { progress.report("#{prefix}#{n} files") } : nil
      before_def_map = progress ? ->(_i : Workspace::Index) { progress.report("#{prefix}Building DefMap", force: true); nil } : nil
      idx = nil.as(Workspace::Index?)
      elapsed = Time.measure do
        project = @project_factory.try(&.call(root)) || Workspace::Project.detect(root, crystal_path)
        project.configured_entries = configured_entries_for(root)
        idx = @session.add_root(
          project,
          workers: @index_workers,
          on_file: on_file,
          before_def_map: before_def_map,
          configure: ->(i : Workspace::Index) {
            i.max_non_project_views = view_budget
            apply_expansion_budgets(i)
            i.on_def_map_capped = ->(stats : Semantics::BuildStats) { warn_def_map_capped(root, stats) }
            i.on_build_yield = -> { build_yield_checkpoint }
            attach_cache(i, project) if cache_enabled?
            nil
          },
        )
      end
      idx = idx.not_nil!
      seeded = idx.seeded > 0 ? ", #{idx.seeded} shared" : ""
      Log.info { "index ready: #{root}: #{idx.size} files in #{elapsed.total_milliseconds.round}ms#{cache_summary(idx)}#{seeded}" }
      report_entry_status(root, idx.project.resolved_entries)
      idx
    end

    private def build_yield_checkpoint : Nil
      if job = Job.current
        job.checkpoint
      elsif Cooperative.relevant?
        Cooperative.checkpoint_now
      else
        @inbox.try(&.foreground_checkpoint)
      end
    end

    private def attach_cache(idx : Workspace::Index, project : Workspace::Project) : Nil
      idx.store = Cache::Store.new(@settings.string?("cache.dir") || Cache::Store.default_dir, project.stdlib_dir, project.crystal_version, project.root)
      local = idx.local = Cache::Local.new(project.root, local_cache_key(project))
      project.children = ->(dir : String) { local.children(dir) }
    rescue ex
      Log.warn { "cache disabled: #{ex.message}" }
      idx.store = nil
      idx.local = nil
    end

    private def local_cache_key(project : Workspace::Project) : String
      "#{project.crystal_version || "unknown"} #{project.target_triple} #{project.crystal_path.join(':')}"
    end

    private def cache_summary(idx : Workspace::Index) : String
      g = idx.store
      l = idx.local
      e = idx.expansion_cache
      exp_total = e.hits + e.persistent_hits + e.misses
      exp_part = "expansions #{e.hits} mem + #{e.persistent_hits} disk / #{exp_total} (#{e.size} entries, #{format_bytes(e.total_bytes)})"
      stats = idx.def_map_stats
      decl_part = ", def map: #{stats}" if stats.expansions > 0 || stats.failed > 0 || stats.any_capped?
      body = if g || l
               "cache: global #{g.try(&.hits) || 0}/#{(g.try(&.hits) || 0) + (g.try(&.misses) || 0)}, " \
               "local #{l.try(&.hits) || 0}/#{(l.try(&.hits) || 0) + (l.try(&.misses) || 0)}, " \
               "dirs #{l.try(&.dir_hits) || 0}/#{(l.try(&.dir_hits) || 0) + (l.try(&.dir_misses) || 0)}, " \
               "#{exp_part}#{decl_part}"
             elsif exp_total > 0 || e.size > 0 || decl_part
               "#{exp_part}#{decl_part}"
             else
               ""
             end
      body.empty? ? "" : " (#{body})"
    end

    private def format_bytes(bytes : Int64) : String
      if bytes >= 1024 * 1024
        "#{(bytes / (1024.0 * 1024.0)).round(1)} MiB"
      elsif bytes >= 1024
        "#{(bytes / 1024.0).round(1)} KiB"
      else
        "#{bytes} B"
      end
    end

    # `opal/clearCache`: drops every root's local cache and the global
    # packs they use, then re-indexes from source.
    private def clear_cache(params : JSON::Any)
      raise ResponseError.new(ErrorCode::ServerNotInitialized, "workspace not indexed") if indexes.empty?
      indexes.each do |idx|
        idx.store.try do |st|
          st.pack_keys.each do |k|
            File.delete?(st.pack_path(k))
            File.delete?(st.expansions_pack_path(k))
          end
        end
        Cache::Local.clear(idx.project.root)
      end
      @session.clear_roots
      @warned_capped_roots.clear
      @warned_entry_roots.clear
      load_index(token: progress_token(params.as_h?.try(&.["workDoneToken"]?)))
      warmup_restart(WarmupRestartTrigger::ClearCache)
      {cleared: true, files: indexes.sum(&.size)}
    end

    private def cache_enabled? : Bool
      @cache_allowed && @settings.bool("cache.enabled")
    end

    # `settings.opal` (or `settings` itself). Settings read once at
    # startup take effect on restart; the rest apply now.
    private def did_change_configuration(params : JSON::Any) : Nil
      raw = params["settings"]?
      section = raw.try { |r| r["opal"]? || r }
      changed = @settings.apply(section)
      return if changed.empty?
      Log.info { "settings changed: #{changed.join(", ")}" }
      later = changed.select { |c| Settings::KEYS.find(&.path.==(c)).try(&.restart) }
      Log.info { "restart to apply: #{later.join(", ")}" } unless later.empty?
      settings_changed(changed)
    end

    # Hook for settings that apply immediately (inlay hints, warm-up, budgets).
    private def settings_changed(changed : Array(String)) : Nil
      refresh_views(["inlayHint"]) if changed.any?(&.starts_with?("inlayHints."))
      if changed.includes?("warmup.enabled")
        @settings.bool("warmup.enabled") ? warmup_restart(WarmupRestartTrigger::Settings, detail: "warmup.enabled") : (@warmup_generation += 1)
      end
      if changed.includes?("budgets.maxNonProjectViews")
        indexes.each { |idx| idx.max_non_project_views = view_budget }
      end
      if changed.includes?("budgets.maxExpansions") || changed.includes?("budgets.macroExpansion")
        @warned_capped_roots.clear
        indexes.each { |idx| apply_expansion_budgets(idx) }
        warmup_restart(WarmupRestartTrigger::Settings, detail: "expansion_budgets")
        reschedule_open_native_diagnostics
      elsif changed.any?(&.starts_with?("diagnostics."))
        reschedule_open_native_diagnostics
      end
    end

    private def view_budget : Int32
      @settings.int("budgets.maxNonProjectViews").clamp(0_i64, Int32::MAX.to_i64).to_i32
    end

    private def apply_expansion_budgets(idx : Workspace::Index) : Nil
      raw_max = @settings.int("budgets.maxExpansions")
      max_exp = raw_max <= 0 ? 0 : Math.min(raw_max, Int32::MAX.to_i64).to_i32
      secs = @settings.float("budgets.macroExpansion")
      max_time = secs <= 0 ? nil : secs.seconds
      idx.set_expansion_budgets(max_exp, max_time)
    end

    private def warn_def_map_capped(root : String, stats : Semantics::BuildStats) : Nil
      return unless @warned_capped_roots.add?(root)
      reasons = [] of String
      reasons << "expansion limit (#{@settings.int("budgets.maxExpansions")})" if stats.capped? && !stats.bytes_capped? && !stats.timed_out?
      reasons << "finished-hook limit" if stats.hooks_capped?
      reasons << "expansion memory limit" if stats.bytes_capped?
      reasons << "expansion time limit (#{@settings.float("budgets.macroExpansion")}s)" if stats.timed_out?
      reasons << "nested fan-out limit on a macro call" if stats.root_capped?
      detail = reasons.empty? ? "expansion budget" : reasons.join(", ")
      hint = if stats.timed_out?
               " Raise `budgets.macroExpansion` (or set to 0) if this project needs more time."
             elsif stats.capped? || stats.hooks_capped?
               " Raise `budgets.maxExpansions` (or set to 0) if this project needs more expansions."
             else
               ""
             end
      msg = "opal: declaration macro expansion hit #{detail} (#{stats}); some macro-generated declarations may be missing.#{hint}"
      @transport.write(JsonRpc.notification("window/showMessage", MessageParams.new(2, msg)))
    end

    private def relative_entry_paths(root : String, paths : Array(String)) : String
      paths.map { |p| Path[p].relative_to(root).to_s rescue p }.join(", ")
    end

    private def report_entry_status(root : String, resolved : Workspace::Project::ResolvedEntries) : Nil
      prefix = @roots.size > 1 ? "#{File.basename(root)}: " : ""
      entries_str = relative_entry_paths(root, resolved.entries)
      missing_str = relative_entry_paths(root, resolved.missing)

      case resolved.source
      in .none?
        Log.info { "entries #{root}: none (loose files, single-file mode)" }
      in .configured?
        Log.info { "entries #{root}: #{entries_str} (from compiler.entries)" }
        unless resolved.missing.empty?
          warn_entry_once(root, "opal: #{prefix}compiler.entries lists missing file(s): #{missing_str} (using #{entries_str}).")
        end
      in .shard_targets?
        Log.info { "entries #{root}: #{entries_str} (from shard.yml targets)" }
        unless resolved.missing.empty?
          warn_entry_once(root, "opal: #{prefix}shard.yml targets.*.main points to missing file(s): #{missing_str} (using #{entries_str}).")
        end
      in .convention?
        Log.info { "entries #{root}: #{entries_str} (from shard.yml name)" }
      in .missing_configured?
        msg = if resolved.missing.empty?
                "opal: #{prefix}compiler.entries is empty; native indexing will use standalone views (single-file mode). Set `compiler.entries` or remove it to use shard.yml."
              else
                "opal: #{prefix}no files from compiler.entries exist (#{missing_str}); native indexing will use standalone views (single-file mode). Check `compiler.entries` in your settings."
              end
        warn_entry_once(root, msg)
      in .missing_targets?
        msg = if resolved.missing.empty?
                "opal: #{prefix}shard.yml targets have no valid `main` file; native indexing will use standalone views (single-file mode). Fix `targets` in shard.yml or set `compiler.entries`."
              else
                "opal: #{prefix}shard.yml targets.*.main points to missing file(s): #{missing_str}; native indexing will use standalone views (single-file mode). Fix `targets` in shard.yml or set `compiler.entries`."
              end
        warn_entry_once(root, msg)
      in .missing?
        detail = if name = resolved.shard_name
                   "no `targets` in shard.yml and no `src/#{name}.cr`"
                 else
                   "no `targets` in shard.yml"
                 end
        warn_entry_once(root, "opal: #{prefix}no entry target found (#{detail}); native indexing will use standalone views (single-file mode). Add `targets` to shard.yml (for apps) or set `compiler.entries` (for libraries).")
      end
    end

    private def warn_entry_once(root : String, msg : String) : Nil
      return unless @warned_entry_roots.add?(root)
      Log.warn { msg }
      @transport.write(JsonRpc.notification("window/showMessage", MessageParams.new(2, msg)))
    end

    # -- text sync ----------------------------------------------------------

    private def did_open(params : JSON::Any) : Nil
      doc = params["textDocument"]
      res = @session.open(doc["uri"].as_s, doc["text"].as_s, doc["version"].as_i64)
      state = res.state.not_nil!
      unless res.reused_on_open
        edited(state.id, res.decls_changed, cancel_all_jobs: res.decls_changed || !res.def_changes.nil?,
          reason: res.reason.snake_name, detail: res.detail)
      end
      schedule_updated_diagnostics(res)
      Log.debug { "didOpen #{state.uri} v#{state.version} (#{state.text.bytesize} bytes)" }
    end

    private def did_change(params : JSON::Any) : Nil
      doc = params["textDocument"]
      changes = params["contentChanges"].as_a.map do |change|
        text = change["text"].as_s
        if range = change["range"]?
          {position(range["start"]), position(range["end"]), text}
        else
          {nil.as(LineCol?), nil.as(LineCol?), text}
        end
      end
      res = @session.change(doc["uri"].as_s, doc["version"].as_i64, changes, @encoding)
      state = res.state.not_nil!
      edited(
        state.id,
        res.decls_changed,
        cancel_all_jobs: res.decls_changed || !res.def_changes.nil?,
        reason: res.reason.snake_name,
        detail: res.detail,
      )
      schedule_updated_diagnostics(res)
      Log.debug do
        ranges = state.tree.changed_ranges.try(&.join(", ")) || "full"
        reason_str = res.detail ? "#{res.reason.snake_name}(#{res.detail})" : res.reason.snake_name
        "didChange #{state.uri} v#{state.version}: #{changes.size} edit(s), changed [#{ranges}], error=#{state.tree.has_error?}, decls_changed=#{res.decls_changed}, reason=#{reason_str}"
      end
    end

    private def did_close(params : JSON::Any) : Nil
      uri = params["textDocument"]["uri"].as_s
      res = @session.close(uri)
      clear_native_diagnostics_for(res.file_id, uri)
      if res.removed
        edited(res.file_id, true, trigger: WarmupRestartTrigger::FileRemoved, reason: "file_removed")
        reschedule_open_native_diagnostics
      elsif res.reverted
        edited(
          res.file_id,
          res.decls_changed,
          cancel_all_jobs: res.decls_changed || !res.def_changes.nil?,
          reason: res.reason.snake_name,
          detail: res.detail,
        )
        schedule_updated_diagnostics(res)
      end
    end

    # FileChangeType: 1 created, 2 changed, 3 deleted.
    private def did_change_watched(params : JSON::Any) : Nil
      any_disk_change = false
      params["changes"].as_a.each do |c|
        uri = c["uri"].as_s
        deleted = c["type"]?.try(&.as_i) == 3
        res = @session.disk_changed(uri, deleted: deleted)
        any_disk_change = true
        next unless res.removed || res.state
        edited(
          res.file_id,
          res.decls_changed,
          cancel_all_jobs: res.decls_changed || !res.def_changes.nil?,
          reason: res.reason.snake_name,
          detail: res.detail,
        )
      end
      reschedule_open_native_diagnostics if any_disk_change
    end

    # -- debug --------------------------------------------------------------

    # `opal/syntaxTree {textDocument: {uri}}` → S-expression of the CST.
    private def syntax_tree(params : JSON::Any)
      uri = params.dig("textDocument", "uri").as_s
      @session.syntax_tree(uri) ||
        raise ResponseError.new(ErrorCode::InvalidParams, "unknown document #{uri}")
    end

    private def position(json : JSON::Any) : LineCol
      LineCol.new(json["line"].as_i64.to_u32, json["character"].as_i64.to_u32)
    end
  end
end
