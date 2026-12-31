require "./server"
require "../compiler"

module Opal::LSP
  # Compiler diagnostics (`crystal build --no-codegen`), published
  # asynchronously.
  #
  # Programs are checked when the index is ready (shard targets), when a
  # file is opened (the programs that require it, unless already checked),
  # and when a file is saved or changed on disk. The compiler reads files
  # from disk, so results describe saved contents; positions are converted
  # with the saved text.
  #
  # Every program is compiled in the directory of its project (the
  # nearest `shard.yml` above the entry point, else the workspace root
  # that holds it), so each project's `lib/` resolves. Entry points are
  # that project's shard targets (`compiler.entries` per workspace root);
  # compiler facts go to the index of the root that holds the entry.
  #
  # Settings `compiler.*` (settings.cr).
  class Server
    @checker : Compiler::Checker? = nil
    # By project directory.
    @toolchains = {} of String => Compiler::Toolchain
    @entry_points = {} of String => Compiler::EntryPoints
    # Entry points checked since the last change on disk.
    @checked = Set(String).new

    getter checker

    private def compiler_enabled? : Bool
      @settings.bool("compiler.enabled")
    end

    # The `crystal` executable, run in the current request's root (for
    # `tool format`, which reads no other file).
    def toolchain : Compiler::Toolchain
      toolchain_in(indexes.empty? ? (@roots.first? || Dir.current) : index.project.root)
    end

    # The toolchain running in *dir*.
    def toolchain_in(dir : String) : Compiler::Toolchain
      @toolchains[dir] ||= begin
        crystal = @settings.string?("compiler.path") || ENV["CRYSTAL"]? || "crystal"
        Compiler::Toolchain.new(crystal, dir)
      end
    end

    # Directory a program at *path* is compiled in: the project above it
    # (a nested project is its own; an installed shard in `lib/` belongs
    # to the project that installed it), else the workspace root holding
    # it, else the primary root.
    def compile_dir(path : String) : String
      dir = Workspace::Project.find_root(path)
      while dir && File.basename(File.dirname(dir)) == "lib" && (outer = Workspace::Project.find_root(File.dirname(dir)))
        dir = outer
      end
      dir || owner_index(path).try(&.project.root) ||
        indexes.first?.try(&.project.root) || @roots.first? || Dir.current
    end

    # Explicit `compiler.entries` paths for *dir*, if the setting applies to
    # it: always on the primary root, and on other workspace roots where at
    # least one configured file exists.
    private def configured_entries_for(dir : String) : Array(String)?
      return nil unless (i = @roots.index(dir)) && (list = @settings.strings?("compiler.entries"))
      full = list.map { |e| File.expand_path(e, dir) }
      (i == 0 || full.any? { |e| File.file?(e) }) ? full : nil
    end

    # Entry points of the project in *dir*: `compiler.entries` relative
    # to it, else its shard targets, else conventional `src/<name>.cr`.
    private def entry_points(dir : String) : Compiler::EntryPoints
      @entry_points[dir] ||= Compiler::EntryPoints.new(dir, configured_entries_for(dir))
    end

    private def start_compiler : Nil
      return unless compiler_enabled?
      checker = Compiler::Checker.new(->(entry : String) { toolchain_in(compile_dir(entry)) },
        ->(file : String, problems : Array(Compiler::Problem)) { publish_problems(file, problems) })
      checker.debounce = @settings.int("compiler.debounceMs").milliseconds
      checker.on_start = ->(entry : String) { check_progress_start(entry) }
      checker.on_finish = ->(entry : String) { check_progress_finish(entry) }
      if @settings.bool("compiler.facts")
        checker.extra_sources_for = ->(entry : String) { [exporter_for(compile_dir(entry))] }
        checker.on_result = ->(entry : String, result : Compiler::Job::Result) { import_facts(entry, result) }
      end
      @checker = checker
      indexes.each { |idx| check_root(idx) }
    end

    @checking_entries = Hash(String, Int32).new(0)
    @check_progress : ProgressHandle? = nil
    @check_progress_starting = false

    private def check_progress_label : String
      @checking_entries.size == 1 ? File.basename(@checking_entries.first_key) : "#{@checking_entries.size} targets"
    end

    private def check_progress_start(entry : String) : Nil
      @checking_entries[entry] += 1
      label = check_progress_label
      if handle = @check_progress
        handle.report(label, force: true)
        return
      end
      return if @check_progress_starting
      @check_progress_starting = true
      handle = begin
        start_progress("Checking project", label, await_create: true)
      ensure
        @check_progress_starting = false
      end
      return unless handle
      if @checking_entries.empty?
        handle.finish
      elsif existing = @check_progress
        handle.finish
        existing.report(check_progress_label, force: true)
      else
        @check_progress = handle
        handle.report(check_progress_label, force: true)
      end
    end

    private def check_progress_finish(entry : String) : Nil
      remaining = @checking_entries[entry]? || 0
      if remaining <= 1
        @checking_entries.delete(entry)
      else
        @checking_entries[entry] = remaining - 1
      end
      if @checking_entries.empty?
        @check_progress.try(&.finish)
        @check_progress = nil
      else
        @check_progress.try &.report(check_progress_label, force: true)
      end
    end

    # Checks the programs of a newly indexed root.
    private def check_root(idx : Workspace::Index) : Nil
      check_entries(entry_points(idx.project.root).targets)
    end

    # A workspace root was removed: its programs' runs, results and
    # facts go, and diagnostics only it reported are cleared. Entries
    # are matched by compile directory under the root (its nested
    # projects too).
    private def forget_root(root : String) : Nil
      prefix = root.ends_with?('/') ? root : root + "/"
      # An entry may be named as the compiler or client named it (a real
      # path for a root added through a symlink).
      gone = ->(e : String) { c = canonical_path(e); c.starts_with?(prefix) && owner_index(c).nil? }
      @checker.try(&.forget { |e| gone.call(e) })
      @checked.reject! { |e| gone.call(e) }
      @entry_facts.reject! { |e, _| gone.call(e) }
      @entry_points.reject! { |d, _| d == root || d.starts_with?(prefix) }
    end

    private def stop_compiler : Nil
      @checker.try(&.stop)
      @checking_entries.clear
      @check_progress.try(&.finish)
      @check_progress = nil
      @stdlib_exports.each_value(&.cancel)
      @exporter_files.each_value { |f| File.delete?(f) }
      @exporter_files.clear
    end

    # The facts exporter for programs compiled in *dir* (it keeps methods
    # under that directory as the client and the real path name it, the
    # compiler may report either for a workspace reached through a
    # symlink), written on first use.
    private def exporter_for(dir : String) : String
      @exporter_files[dir] ||= begin
        path = File.join(Dir.tempdir, "opal-facts-#{Process.pid}-#{@exporter_files.size}.cr")
        roots = [dir, (File.realpath(dir) rescue dir)].uniq
        File.write(path, Compiler::Exporter.source(roots))
        path
      end
    end

    @exporter_files = {} of String => String
    # Facts per entry point; merged into the index of the entry's root.
    @entry_facts = {} of String => Workspace::CompilerFacts

    # -- stdlib facts (Compiler::StdlibExport) --

    # Exports run this session and their facts, by `#stdlib_facts_key`.
    @stdlib_exports = {} of String => Compiler::StdlibExport
    @stdlib_facts = {} of String => Workspace::CompilerFacts
    # Keys whose pack is being read (headers parsed off the request thread).
    @stdlib_restoring = Set(String).new

    # Same as the global pack key; without a cache, the stdlib and target.
    private def stdlib_facts_key(idx : Workspace::Index) : String?
      std = idx.project.stdlib_dir || return nil
      target = idx.project.target_triple
      idx.store.try(&.stdlib_facts_key(target)) || "#{std} #{target}"
    end

    # Starts the stdlib export of every root whose stdlib has no facts
    # yet (once per key and session: a failed export is retried on the
    # next start). Called after a check completes.
    private def export_stdlib_facts : Nil
      indexes.each do |idx|
        key = stdlib_facts_key(idx) || next
        next if @stdlib_facts.has_key?(key) || @stdlib_exports.has_key?(key) || @stdlib_restoring.includes?(key)
        export = @stdlib_exports[key] = Compiler::StdlibExport.new(toolchain_in(idx.project.root).crystal, idx.project.stdlib_dir.not_nil!)
        target = idx.project.target_triple
        spawn(name: "opal-stdlib-facts") do
          progress = start_progress("Exporting stdlib facts", await_create: true)
          begin
            facts = export.run || next
            @stdlib_facts[key] = facts
            written = false
            indexes.each do |i|
              next unless stdlib_facts_key(i) == key
              if !written && (store = i.store)
                store.write_stdlib_facts(target, facts)
                written = true
              end
              i.stdlib_facts = facts
            end
          rescue ex
            Log.error(exception: ex) { "stdlib facts export failed" }
          ensure
            progress.try(&.finish)
          end
        end
      end
    end

    # Cached stdlib facts of *idx*: this session's, else the global
    # pack's, whose headers are parsed on a thread of its own first (the
    # index applies them when they arrive).
    private def restore_stdlib_facts(idx : Workspace::Index) : Nil
      key = stdlib_facts_key(idx) || return
      if facts = @stdlib_facts[key]?
        idx.stdlib_facts = facts
        return
      end
      return if @stdlib_exports.has_key?(key) || @stdlib_restoring.includes?(key)
      facts = idx.store.try(&.read_stdlib_facts(idx.project.target_triple)) || return
      @stdlib_restoring << key
      spawn(name: "opal-stdlib-facts") do
        done = Channel(Nil).new(1)
        Fiber::ExecutionContext::Isolated.new("opal-stdlib-facts") { facts.prepare; done.send(nil) }
        done.receive
        @stdlib_restoring.delete(key)
        @stdlib_facts[key] = facts
        indexes.each { |i| i.stdlib_facts = facts if stdlib_facts_key(i) == key }
      end
    end

    # Takes the facts from one check. A section that the compile did not
    # reach (an error stopped it first) keeps the entry's previous facts.
    private def import_facts(entry : String, result : Compiler::Job::Result) : Nil
      parsed = Compiler::Exporter::Facts.parse(result.stdout)
      if (ms = parsed.methods) && ms.empty? && (ivs = parsed.ivars) && !ivs.empty?
        Log.warn { "compiler facts: no methods under #{compile_dir(entry)} for #{entry} (path form mismatch?)" }
      end
      old = @entry_facts[entry]?
      idx = facts_index(entry)
      methods = if parsed_methods = parsed.methods
                  idx ? filter_project_methods(idx, parsed_methods) : parsed_methods
                else
                  old.try(&.methods) || [] of Compiler::Exporter::MethodFact
                end
      ivars = parsed.ivars || old.try(&.ivars) || [] of Compiler::Exporter::IvarFact
      @entry_facts[entry] = Workspace::CompilerFacts.snapshot(methods, ivars)
      idx.try(&.local).try(&.write_facts(entry_facts_of(idx)))
      apply_entry_facts
      export_stdlib_facts if result.completed?
    end

    # Drops obvious plain handwritten source defs before snapshotting / header
    # parsing, keeping anything inside a `MacroCall` or `InlineMacro` or whose
    # indexed tree cannot be verified against the saved disk text.
    private def filter_project_methods(
      idx : Workspace::Index,
      methods : Array(Compiler::Exporter::MethodFact),
      digests : Hash(String, UInt64)? = nil,
    ) : Array(Compiler::Exporter::MethodFact)
      return methods if methods.empty?
      Workspace::CompilerFacts.filter_source_defs(methods, ->(path : String) { filter_file_info(idx, path, digests) })
    end

    private def filter_file_info(
      idx : Workspace::Index,
      path : String,
      digests : Hash(String, UInt64)?,
    ) : {String, Items::ItemTree}?
      entry = idx.entry_for_path?(path) || return nil
      return nil if entry.items.recovered
      return nil unless File.file?(path)
      text = File.read(path)
      if (state = vfs.file?(VFS.uri_for(path))) && state.overlay? && state.text != text
        return nil
      end
      if digests && (expected = digests[path]?) && StableHash.hash(text) != expected
        return nil
      end
      {text, entry.items}
    rescue IO::Error | File::Error
      nil
    end

    # The index an entry point's facts belong to.
    private def facts_index(entry : String) : Workspace::Index?
      owner_index(entry) || indexes.first?
    end

    private def entry_facts_of(idx : Workspace::Index?) : Hash(String, Workspace::CompilerFacts)
      @entry_facts.select { |e, _| facts_index(e).same?(idx) }
    end

    # Writes every index's facts to its local cache (after a cache clear).
    private def write_all_facts : Nil
      indexes.each { |idx| idx.local.try(&.write_facts(entry_facts_of(idx))) }
    end

    # Facts of the previous session (local cache), applied before the
    # first check; each file's facts apply only while its text matches
    # the digest taken with them. The first check replaces them.
    private def restore_facts(only : Workspace::Index? = nil) : Nil
      return unless compiler_enabled? && @settings.bool("compiler.facts")
      restored = false
      (only ? [only] : indexes).each do |idx|
        restore_stdlib_facts(idx)
        saved = idx.local.try(&.read_facts) || next
        saved.each do |e, f|
          next unless facts_index(e).same?(idx)
          filtered = filter_project_methods(idx, f.methods, f.digests)
          @entry_facts[e] = filtered.size == f.methods.size ? f : Workspace::CompilerFacts.new(filtered, f.ivars, f.digests)
        end
        restored = true unless saved.empty?
      end
      apply_entry_facts if restored
    end

    @facts_gen = 0

    # Sets each index's facts to the merge of its entries' facts.
    # Headers are parsed on an isolated thread before installing the facts,
    # so the request fiber does not block on header parsing in `Index#map_of`.
    private def apply_entry_facts : Nil
      gen = (@facts_gen += 1)
      pending = [] of {Workspace::Index, Workspace::CompilerFacts}
      indexes.each do |idx|
        mine = entry_facts_of(idx)
        digests = {} of String => UInt64
        mine.each_value { |f| digests.merge!(f.digests) }
        merged = Workspace::CompilerFacts.new(
          mine.values.flat_map(&.methods).uniq,
          mine.values.flat_map(&.ivars).uniq, digests)
        next if idx.facts == merged
        pending << {idx, merged}
      end
      return if pending.empty?

      if pending.any? { |(_, merged)| !merged.methods.empty? }
        done = Channel(Nil).new(1)
        Fiber::ExecutionContext::Isolated.new("opal-entry-facts") do
          begin
            pending.each { |(_, merged)| merged.prepare }
          rescue ex
            Log.error(exception: ex) { "preparing compiler facts failed" }
          ensure
            done.send(nil)
          end
        end
        done.receive
      else
        pending.each { |(_, merged)| merged.prepare }
      end
      return unless @facts_gen == gen

      changed = false
      pending.each do |idx, merged|
        next unless indexes.includes?(idx)
        next if idx.facts == merged
        idx.facts = merged
        changed = true
        Log.info { "compiler facts: #{merged.methods.size} methods, #{merged.ivars.size} ivars (#{idx.project.root})" }
      end
      # Hints and tokens computed before the facts may have been unknown.
      refresh_views if changed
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

    # didOpen: check the programs containing *uri* once. Programs checked
    # already are not rerun, but their last problems for the file are
    # published again: clients drop a document's diagnostics on close
    # (Neovim's `:e` is didClose + didOpen).
    private def compiler_opened(uri : String) : Nil
      entries = entries_for(uri) || return
      fresh = entries.reject { |e| @checked.includes?(e) }
      check_entries(fresh)
      if fresh.size < entries.size && (checker = @checker) && (path = VFS.path_for(uri))
        problems = checker.problems(path)
        publish_problems(path, problems) unless problems.empty?
      end
    end

    # didSave / disk change of *uri*: everything checked before is stale.
    private def compiler_saved(uri : String) : Nil
      entries = entries_for(uri) || return
      @checked.clear
      check_entries(entries)
    end

    private def check_entries(entries : Array(String)) : Nil
      checker = @checker || return
      return if entries.empty?
      @checked.concat(entries)
      checker.check(entries)
    end

    private def entries_for(uri : String) : Array(String)?
      return unless @checker
      program_entries(uri)
    end

    # Programs that contain *uri* (a saved `.cr` file).
    private def program_entries(uri : String) : Array(String)?
      path = VFS.path_for(uri) || return
      return unless path.ends_with?(".cr") && File.file?(path)
      return if indexes.empty?
      idx = index_for(vfs.id_for(uri))
      entry_points(compile_dir(path)).for(path) do |p|
        idx.entry?(vfs.id_for(VFS.uri_for(p))).try(&.requires)
      end
    end

    # *path* under the name the server uses for it (`VFS#canonical_uri`).
    private def canonical_path(path : String) : String
      VFS.path_for(vfs.canonical_uri(VFS.uri_for(path))) || path
    end

    # -- single diagnostic publication aggregator ----------------------------

    NATIVE_DIAG_SLICE      = 50.milliseconds
    NATIVE_DIAG_MAX_SLICES = 40

    # Per real file, the URI its diagnostics were last published under. A
    # file can change names (the compiler and the client name files
    # differently, a folder alias appears): the old name is cleared, or a
    # client that keys diagnostics by URI keeps them.
    @published_uris = {} of String => String
    # Keys for which a non-empty diagnostics list is currently published in
    # the client (so clearing back to `[]` always publishes, while clean files
    # that never had diagnostics do not emit redundant empty notifications).
    @published_nonempty = Set(String).new
    # Separate per-source diagnostic buckets keyed by canonical realpath key.
    @compiler_diagnostics = {} of String => {String, Array(Diagnostic)}
    @native_diagnostics = {} of String => {String, Int64?, Array(Diagnostic)}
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
      had_native = @native_diagnostics.has_key?(key)
      if diags.empty?
        @native_diagnostics.delete(key)
        publish_aggregated(key, client_uri, clear_version: doc_ver) if had_native
      else
        @native_diagnostics[key] = {client_uri, doc_ver, diags}
        publish_aggregated(key, client_uri)
      end
    end

    private def clear_native_diagnostics_for(file_id : FileId, uri : String) : Nil
      @pending_diagnostics.delete(file_id)
      @native_diag_gen[file_id] = (@native_diag_gen[file_id]? || 0_u64) + 1_u64
      key = diag_file_key(uri)
      removed = @native_diagnostics.delete(key)
      return unless removed
      client_uri = vfs.client_uri(file_id)
      publish_aggregated(key, client_uri)
    end

    # Bumps program generation and re-evaluates all open overlays (or clears
    # all published native diagnostics when `diagnostics.enabled` is false).
    private def reschedule_open_native_diagnostics : Nil
      @pending_diagnostics.clear
      @program_diag_gen += 1
      unless native_diagnostics_enabled?
        keys = @native_diagnostics.keys
        keys.each do |key|
          entry = @native_diagnostics.delete(key) || next
          publish_aggregated(key, entry[0])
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

    private def publish_problems(file : String, problems : Array(Compiler::Problem), *, force : Bool = false) : Nil
      lines = File.file?(file) ? LineIndex.new(File.read(file)) : LineIndex.new("")
      diagnostics = problems.map { |p| diagnostic_json(p, lines) }
      uri = vfs.client_uri(VFS.uri_for(file))
      key = diag_file_key(file)
      had_compiler = @compiler_diagnostics.has_key?(key)
      if diagnostics.empty?
        @compiler_diagnostics.delete(key)
      else
        @compiler_diagnostics[key] = {uri, diagnostics}
      end
      publish_aggregated(key, uri, force: force || !diagnostics.empty? || had_compiler)
    rescue ex
      Log.error(exception: ex) { "publishing diagnostics for #{file} failed" }
    end

    # Merges `"crystal"` and `"opal"` diagnostic buckets for *key* and writes
    # a single `textDocument/publishDiagnostics` notification. Suppresses
    # `"opal"` diagnostics on lines already covered by an authoritative
    # `"crystal"` diagnostic.
    private def publish_aggregated(key : String, uri : String, *, force : Bool = false, clear_version : Int64? = nil) : Nil
      comp = @compiler_diagnostics[key]?.try(&.[1]) || [] of Diagnostic
      nat_entry = @native_diagnostics[key]?
      nat = nat_entry ? nat_entry[2] : [] of Diagnostic

      merged = merge_diagnostics(comp, nat)
      if merged.empty? && !force && !@published_nonempty.includes?(key)
        return
      end

      if (old = @published_uris[key]?) && old != uri
        @transport.write(JsonRpc.notification("textDocument/publishDiagnostics", PublishDiagnosticsParams.new(old, [] of Diagnostic)))
      end
      @published_uris[key] = uri
      if merged.empty?
        @published_nonempty.delete(key)
      else
        @published_nonempty << key
      end

      # Attach document `version` only when publishing pure native diagnostics
      # that match the current open overlay version (disk-based compiler
      # diagnostics may lag unsaved edits and omit `version`).
      version : Int64? = nil
      if comp.empty? && (ver = nat_entry ? nat_entry[1] : clear_version)
        if (cur = vfs.file?(vfs.canonical_uri(uri))) && cur.overlay? && cur.version == ver
          version = ver
        end
      end

      @transport.write(JsonRpc.notification("textDocument/publishDiagnostics", PublishDiagnosticsParams.new(uri, merged, version: version)))
    end

    private def merge_diagnostics(comp : Array(Diagnostic), nat : Array(Diagnostic)) : Array(Diagnostic)
      return comp if nat.empty?
      return nat if comp.empty?
      comp_lines = comp.map(&.range.start.line).to_set
      merged = comp.dup
      nat.each do |d|
        merged << d unless comp_lines.includes?(d.range.start.line)
      end
      merged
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

    private def diagnostic_json(p : Compiler::Problem, lines : LineIndex) : Diagnostic
      related = p.trace.compact_map do |f|
        next if f.message == Compiler::Output::MACRO_FRAME && f.file == p.file && f.line == p.frame.line
        index = f.file == p.file ? lines : (File.file?(f.file) ? LineIndex.new(File.read(f.file)) : next)
        DiagnosticRelatedInformation.new(Location.new(vfs.client_uri(VFS.uri_for(f.file)), frame_range(f, index)), f.message)
      end
      Diagnostic.new(
        range: frame_range(p.frame, lines),
        severity: p.severity.error? ? 1 : 2,
        source: "crystal",
        message: p.message,
        related_information: related,
      )
    end

    # Compiler columns count codepoints (UTF-32 units). A zero or missing
    # size covers the identifier at the position, else one character.
    private def frame_range(f : Compiler::Frame, lines : LineIndex)
      line = (f.line - 1).clamp(0, nil).to_u32
      col = (f.column - 1).clamp(0, nil).to_u32
      start = lines.offset(LineCol.new(line, col), PositionEncoding::UTF32)
      size = f.size || 0
      stop = if size > 0
               lines.offset(LineCol.new(line, col + size), PositionEncoding::UTF32)
             else
               word_end(lines, start)
             end
      range_json(lines, TextRange.new(start, stop))
    end

    private def word_end(lines : LineIndex, start : UInt32) : UInt32
      bytes = lines.text.to_slice
      limit = lines.line_range(lines.line_of(start)).end
      stop = start
      while stop < limit && (bytes[stop].unsafe_chr.ascii_alphanumeric? || bytes[stop] == '_'.ord || bytes[stop] >= 0x80)
        stop += 1
      end
      stop += 1 if stop < limit && stop > start && bytes[stop].unsafe_chr.in?('?', '!')
      stop == start && start < limit ? start + 1 : stop
    end
  end
end
