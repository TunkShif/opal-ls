require "./project"
require "./cache_adapter"
require "../platform/memory"
require "../platform/parallel"
require "../runtime/phase_timer"
require "./vfs"
require "../semantics/def_map"
require "../semantics/def_map_builder"
require "../semantics/def_id"

module Opal::Workspace
  # Item trees for every indexed file, and `DefMap`s over program views.
  #
  # Files come from two sources:
  # - the require closure of the prelude and of every workspace file
  #   (stdlib, shards in `lib/`, required project files);
  # - all `.cr` files under the project root (not in nested projects).
  #
  # A *view* is what one program can see, like the compiler would compile
  # it: the prelude plus the require closure of its root files. The
  # project view's roots are `Project#program_roots` (shard targets, else
  # `src/`); a workspace file outside that closure (a script, a spec) gets
  # a view of its own, so it sees what it requires but nothing else, and
  # the project does not see it. `#def_map` is the project view's map.
  #
  # Only item trees are kept for closed files; syntax trees are dropped
  # after lowering. Open buffers come from the VFS and override disk.
  #
  # DefMaps are rebuilt from item trees when a file of their view changes
  # its item fingerprint, or when a macro has reflected a `def` body in
  # that file and the body text changed. Other edits inside method bodies
  # keep the fingerprint and do not rebuild (`#rebuilds` counts rebuilds).
  class Index
    # Classification of every `Index#update_with_changes` outcome and
    # non-edit `invalidate_maps` trigger, for lightweight perf observability.
    enum UpdateReason
      Unchanged
      PositionsOnly
      DanglingCutoff
      EarlyCutoffInPlace
      EarlyCutoffPlainDef
      NewEntryIsolated
      RebuildNewEntry
      RebuildUnsavedChanged
      RebuildRequiresChanged
      RebuildReflectedBody
      RebuildNoLiveMap
      RebuildMacroCallChanged
      RebuildDeclChanged
      RebuildDefGuard
      RebuildEarlyCutoffRejected
      InvalidateInitialLoad
      InvalidateFileRemoved
      InvalidateExpansionBudgets
      InvalidateCompilerFacts
      InvalidateStdlibFacts
      InvalidateUnsavedRequires

      def rebuild? : Bool
        value >= RebuildNewEntry.value
      end

      def snake_name : String
        to_s.underscore
      end
    end

    MAX_INVALIDATION_EVENTS = 32

    record InvalidationEvent,
      file : String?,
      reason : UpdateReason,
      detail : String?,
      has_error : Bool,
      timestamp_ms : Int64

    record Entry,
      path : String,
      items : Items::ItemTree,
      fingerprint : UInt64,
      structural_fingerprint : UInt64,
      requires : Array(String),
      resolved_requires : Hash(String, Array(String)) = {} of String => Array(String),
      text_hash : UInt64? = nil,
      disk_stamp : {Int64, Int64}? = nil

    # Identifier-like words of each workspace file (not the stdlib or
    # shards), for narrowing reference searches: a file can only refer to
    # `foo` if it contains the word. Hashes keep it small; a collision
    # only adds a candidate file. `StableHash`, so the sets can be cached.
    @words = {} of FileId => Set(UInt64)

    # A program view: root files and the DefMap over their closure.
    class View
      getter roots : Array(FileId)
      property def_map : Semantics::DefMap? = nil
      property files : Set(FileId)? = nil
      # Non-nil while a fiber is cooperatively building this view's DefMap;
      # closing the channel wakes any concurrent waiters.
      property building : Channel(Nil)? = nil

      def initialize(@roots)
      end
    end

    # Raised internally when an edit mutates `ItemTree`s or invalidates views
    # while a `DefMapBuilder#build` is yielded, so the build discards its
    # partial state and retries cleanly.
    private class StaleBuild < Exception
    end

    getter project : Project
    getter vfs : VFS
    getter rebuilds = 0
    getter last_update_reason : UpdateReason = UpdateReason::Unchanged
    getter last_update_detail : String? = nil
    @update_reason_counts = Hash(UpdateReason, Int64).new(0_i64)
    @invalidation_events = Deque(InvalidationEvent).new(MAX_INVALIDATION_EVENTS)
    # Optional persistent cache adapter attached by a native host (nil: no disk
    # cache). See `Cache::IndexAdapter` and `design/persistent-cache.md`.
    property cache_adapter : CacheAdapter? = nil
    # Library item trees another root's index already has (path → size,
    # mtime, tree): reused while the file is unchanged on disk, so a
    # second root doesn't parse the stdlib again. Read-only during `#load`.
    property seed : Hash(String, {Int64, Int64, Items::ItemTree})? = nil
    @seed_hits = Atomic(Int32).new(0)
    @parsed = Atomic(Int32).new(0)
    @entries = {} of FileId => Entry
    @project_view = View.new([] of FileId)
    # Views of workspace files outside the project's closure, by file.
    @file_views = {} of FileId => View
    # LRU of non-project views with a built DefMap; idle views past
    # `max_non_project_views` have their `def_map` dropped and rebuilt on demand.
    @non_project_lru = [] of View
    # Reverse dependency index: files → views whose `files` set includes them.
    @view_deps = {} of FileId => Set(View)
    property max_non_project_views : Int32 = 12
    # Session-level cache of declaration-level macro expansions across DefMap rebuilds.
    getter expansion_cache = Semantics::ExpansionCache.new
    property max_expansions : Int32 = Semantics::DefMapBuilder::MAX_EXPANSIONS
    property max_finished_hooks : Int32 = Semantics::DefMapBuilder::MAX_FINISHED_HOOKS
    property max_expansion_time : Time::Span? = Semantics::DefMapBuilder::MAX_EXPANSION_TIME
    property on_expansion_failure : Proc(Semantics::ExpansionFailure, Nil)? = nil
    property macro_stdout_io : IO? = nil
    property on_def_map_capped : Proc(Semantics::BuildStats, Nil)? = nil
    # Optional post-build hooks invoked after a view's `DefMap` is built and
    # its visible file closure is finalized, before publishing `view.def_map`.
    @post_build_hooks = [] of Proc(Semantics::DefMap, Set(FileId), Nil)
    # Optional cooperative yield hook invoked periodically during `DefMap`
    # builds (e.g. `LSP::Job.checkpoint` / `Cooperative.checkpoint_now`).
    property on_build_yield : Proc(Nil)? = nil
    property build_yield_interval : Time::Span = Semantics::DefMapBuilder::DEFAULT_YIELD_INTERVAL
    # Incremented on every `ItemTree` mutation or map invalidation so a
    # paused cooperative `DefMapBuilder#build` aborts instead of reading
    # mutated trees or publishing a stale map.
    @tree_generation = 0_u64

    def set_expansion_budgets(max_expansions : Int32, max_expansion_time : Time::Span?) : Nil
      clamped = max_expansions < 0 ? 0 : max_expansions
      finished_hooks = clamped == 0 ? 0 : Math.max(Semantics::DefMapBuilder::MAX_FINISHED_HOOKS, clamped // 10)
      return if @max_expansions == clamped && @max_finished_hooks == finished_hooks && @max_expansion_time == max_expansion_time
      @max_expansions = clamped
      @max_finished_hooks = finished_hooks
      @max_expansion_time = max_expansion_time
      invalidate_maps(UpdateReason::InvalidateExpansionBudgets)
    end

    # Registers a post-build hook invoked after each view's `DefMap` is built
    # and its visible file closure is finalized, before publishing `view.def_map`.
    def on_def_map_built(&hook : Semantics::DefMap, Set(FileId) -> Nil) : Nil
      @post_build_hooks << hook
    end

    def initialize(@project : Project, @vfs : VFS)
    end

    # The project view's DefMap.
    def def_map : Semantics::DefMap
      loop do
        begin
          return map_of(@project_view)
        rescue StaleBuild
          next
        end
      end
    end

    # The project view's DefMap (built on demand, as `#def_map`) and every
    # other view whose DefMap is already built. Spec and file views are
    # not built just to list symbols.
    def each_built_def_map(& : Semantics::DefMap ->) : Nil
      yield def_map
      each_view do |view|
        next if view.same?(@project_view)
        if map = view.def_map
          yield map
        end
      end
    end

    # DefMap of the view that *file* belongs to.
    def def_map_for(file : FileId) : Semantics::DefMap
      loop do
        begin
          view = view_for(file)
          map = map_of(view)
          if view.same?(@project_view) && !files_of(view).includes?(file)
            return map_of(view_for(file))
          end
          return map
        rescue StaleBuild
          next
        end
      end
    end

    # Already-built DefMap of the view that *file* belongs to, without
    # creating views or building maps.
    def built_def_map_for?(file : FileId) : Semantics::DefMap?
      if (map = @project_view.def_map) && @project_view.files.try(&.includes?(file))
        return map
      end
      entry = @entries[file]? || return @project_view.def_map
      return @library_view.try(&.def_map) if library_path?(entry.path)
      if (group = spec_group(entry))
        return @spec_views[group]?.try(&.def_map)
      end
      if (sv = @support_views[file]?)
        return sv.def_map
      end
      if entry.path.includes?("/spec/")
        @spec_views.each_value do |v|
          if (map = v.def_map) && v.files.try(&.includes?(file))
            return map
          end
        end
      end
      if (fv = @file_views[file]?)
        return fv.def_map
      end
      @nested_views.each_value do |v|
        if (map = v.def_map) && v.files.try(&.includes?(file))
          return map
        end
      end
      nil
    end

    # The project view when *file* is in its closure (or not indexed),
    # else the file's own view.
    def view_for(file : FileId) : View
      if @project_view.def_map.nil? && @entries.has_key?(file)
        roots = view_roots(@project_view)
        # Roots cannot drop out of the closure. For other indexed files,
        # only the actual program walk can resolve macro-generated requires.
        map_of(@project_view) unless roots.empty? || roots.includes?(file)
      end
      return @project_view if files_of(@project_view).includes?(file)
      entry = @entries[file]? || return @project_view
      # A stdlib or shard file outside the project's closure (opened by
      # go-to-definition, or required only by specs): the union view over
      # everything indexed, since such a file is usually part of a larger
      # library program (`spec/context.cr` needs `spec/example.cr`).
      return library_view if library_path?(entry.path)
      if (group = spec_group(entry))
        return spec_view(group)
      end
      # A support file of the specs (`spec/test_project/...`, required by
      # the helper): the spec program it belongs to.
      if (view = spec_view_containing(file, entry))
        return view
      end
      @file_views[file] ||= begin
        # Inside a nested project (its own `shard.yml` below the root):
        # that project's program, else the file alone.
        sub = Project.find_root(entry.path)
        if sub && sub != @project.root && (view = nested_view(sub, file))
          view
        else
          View.new([file])
        end
      end
    end

    # Library methods may rely on extensions installed only by a consuming
    # spec program. Look for evidence in that closure without merging its
    # declarations into the project or building a second DefMap.
    def spec_extension?(file : FileId, name : String) : Bool
      return false unless files_of(@project_view).includes?(file)
      helper_groups(@project.root).any? do |group|
        files = files_of(spec_view(group))
        files.includes?(file) && files.any? do |id|
          next false if files_of(@project_view).includes?(id)
          entry = @entries[id]? || next false
          found = false
          entry.items.each_item do |item|
            found = true if (item.kind.def? || item.kind.macro?) && item.name == name
          end
          found
        end
      end
    end

    def isolated_project_file?(file : FileId) : Bool
      view = view_for(file)
      return false unless @file_views[file]?.try(&.same?(view))
      return false if @nested_views.each_value.any?(&.same?(view))
      @project.resolved_entries.has_shard
    end

    @nested_views = {} of String => View
    @loaded_nested_specs = Set(String).new
    @library_view : View? = nil
    # Spec programs by (project root, first required file).
    @spec_views = {} of {String, String} => View

    # `crystal spec` compiles every `spec/**/*_spec.cr` of a project as one
    # program. Spec files whose first `require` is the same file (the
    # spec helper) are grouped into one view the same way: they are
    # written to compile together, and one view means one DefMap and one
    # summary cache however many of them are open.
    private def spec_group(entry : Entry) : {String, String}?
      return nil unless entry.path.ends_with?("_spec.cr")
      root = Project.find_root(entry.path) || @project.root
      spec_dir = File.join(root, "spec") + "/"
      return nil unless entry.path.starts_with?(spec_dir)
      first = entry.requires.first?
      return nil unless first
      {root, top_helper(first, spec_dir)}
    end

    # Per-directory helpers usually chain up (`spec/a/b/spec_helper.cr`
    # requires `../spec_helper`): follow first requires while they stay
    # in `spec/` and are named like the helper, so every spec of the
    # project lands in one group.
    private def top_helper(helper : String, spec_dir : String) : String
      seen = Set{helper}
      name = File.basename(helper)
      cur = helper
      while (e = @entries[id_of(cur)]?) && (nxt = e.requires.first?)
        break unless nxt.starts_with?(spec_dir) && File.basename(nxt).in?(name, "spec_helper.cr") && seen.add?(nxt)
        cur = nxt
      end
      cur
    end

    private def spec_view_containing(file : FileId, entry : Entry) : View?
      return @support_views[file] if @support_views.has_key?(file)
      @support_views[file] = spec_view_containing_uncached(file, entry)
    end

    private def spec_view_containing_uncached(file : FileId, entry : Entry) : View?
      root = Project.find_root(entry.path) || @project.root
      return nil unless entry.path.starts_with?(File.join(root, "spec") + "/")
      # Build the views of this project's spec groups (cheap: one per
      # helper), then pick the one whose closure has the file.
      helper_groups(root).each do |g|
        v = spec_view(g)
        return v if files_of(v).includes?(file)
      end
      nil
    end

    @helper_groups = {} of String => Array({String, String})
    # File → its spec program, for support files (cleared with the views).
    @support_views = {} of FileId => View?

    private def helper_groups(root : String) : Array({String, String})
      @helper_groups[root] ||= helper_groups_uncached(root)
    end

    private def helper_groups_uncached(root : String) : Array({String, String})
      ensure_nested_specs_loaded(root)
      spec_dir = File.join(root, "spec") + "/"
      groups = Set({String, String}).new
      @entries.each_value do |e|
        next unless e.path.ends_with?("_spec.cr") && e.path.starts_with?(spec_dir)
        g = spec_group(e)
        groups << g if g
      end
      groups.to_a
    end

    private def spec_view(group : {String, String}) : View
      @spec_views[group] ||= begin
        root, helper = group
        ensure_nested_specs_loaded(root)
        spec_dir = File.join(root, "spec") + "/"
        files = [] of FileId
        @entries.each do |id, e|
          next unless e.path.ends_with?("_spec.cr") && e.path.starts_with?(spec_dir)
          first = e.requires.first? || next
          files << id if top_helper(first, spec_dir) == helper && Project.find_root(e.path) == root
        end
        View.new(files.sort_by { |id| @entries[id]?.try(&.path) || "" })
      end
    end

    private def ensure_nested_specs_loaded(root : String) : Nil
      return if root == @project.root || !@loaded_nested_specs.add?(root)
      spec_dir = File.join(root, "spec")
      return unless File.directory?(spec_dir)
      nested = Project.new(root, [] of String, nil, nil, @project.target_triple)
      specs = nested.source_files.select { |p| p.starts_with?(spec_dir + "/") && p.ends_with?("_spec.cr") }
      load_missing(specs)
    end

    # Every indexed file (what the old single DefMap covered).
    private def library_view : View
      @library_view ||= begin
        v = View.new([] of FileId)
        set_view_files(v, @entries.keys.to_set)
        v
      end
    end

    # The program view of the nested project at *root*, when *file* is in
    # its closure. Its files are indexed on first use.
    private def nested_view(root : String, file : FileId) : View?
      view = @nested_views[root] ||= begin
        # The nested project's own resolver stays disk-only.
        nested = Project.new(root, [] of String, nil, nil, @project.target_triple)
        paths = nested.program_roots
        load_missing(paths)
        View.new(paths.map { |p| id_of(p) })
      end
      files_of(view).includes?(file) ? view : nil
    end

    # Files taken from `#seed` / parsed, by `#load` and later loads.
    def seeded : Int32
      @seed_hits.get
    end

    def parsed : Int32
      @parsed.get
    end

    # Item trees of library files not open in an editor, with their size
    # and mtime now (a `#seed` for another root's index).
    def library_trees : Hash(String, {Int64, Int64, Items::ItemTree})
      out = {} of String => {Int64, Int64, Items::ItemTree}
      @entries.each do |id, e|
        next unless library_path?(e.path)
        next if @vfs.open?(@vfs.uri(id))
        info = File.info?(e.path) || next
        out[e.path] = {info.size, Index.mtime(info), e.items}
      end
      out
    end

    # In the stdlib or a shard (a `CRYSTAL_PATH` entry).
    def library_file?(file : FileId) : Bool
      @entries[file]?.try { |e| library_path?(e.path) } || false
    end

    # In the stdlib (`Project#stdlib_dir`), not a shard.
    def stdlib_file?(file : FileId) : Bool
      dir = @project.stdlib_dir || return false
      @entries[file]?.try { |e| e.path.starts_with?(dir.ends_with?('/') ? dir : dir + "/") } || false
    end

    private def library_path?(path : String) : Bool
      @project.crystal_path.any? { |d| path.starts_with?(d.ends_with?('/') ? d : d + "/") }
    end

    # Files visible in *file*'s view.
    def visible_files(file : FileId) : Set(FileId)
      loop do
        begin
          view = view_for(file)
          if view.same?(@project_view)
            map_of(view)
            view = view_for(file)
          end
          return files_of(view)
        rescue StaleBuild
          next
        end
      end
    end

    private def map_of(view : View) : Semantics::DefMap
      if existing = view.def_map
        touch_non_project_view(view)
        return existing
      end
      PhaseTimer.measure_def_map { map_of_slow(view) }
    end

    private def map_of_slow(view : View) : Semantics::DefMap
      enter_gen = @tree_generation
      loop do
        if existing = view.def_map
          touch_non_project_view(view)
          return existing
        end
        if waiter = view.building
          waiter.receive?
          @on_build_yield.try(&.call)
          raise StaleBuild.new if @tree_generation != enter_gen
          next
        end

        build_gen = @tree_generation
        gate = Channel(Nil).new
        view.building = gate
        built : Semantics::DefMap? = nil
        begin
          @rebuilds += 1
          visible = files_of(view)
          roots = view_roots(view)
          extra = if view == @library_view
                    visible.to_a.sort_by! { |id| @entries[id]?.try(&.path) || "" }
                  else
                    [] of FileId
                  end
          on_yield = if cb = @on_build_yield
                       -> {
                         cb.call
                         raise StaleBuild.new if @tree_generation != build_gen
                       }
                     end
          builder = make_builder(on_yield: on_yield)
          candidate = builder.build(roots, extra)
          raise StaleBuild.new if @tree_generation != build_gen
          if candidate.stats.any_capped?
            @on_def_map_capped.try &.call(candidate.stats)
          end
          if view == @library_view
            unless builder.visited.subset_of?(visible)
              updated = visible.dup
              builder.visited.each { |id| updated << id }
              set_view_files(view, updated)
              visible = updated
            end
          elsif builder.visited != visible
            # `visited` is the files the walk actually reached. A require that
            # exists only in a false reflection branch stays in the static
            # closure and drops out here. A require emitted by a macro is in
            # `visited` and was missing from that closure. Roots are visited.
            updated = builder.visited.dup
            set_view_files(view, updated)
            visible = updated
          end
          @post_build_hooks.each &.call(candidate, visible)
          raise StaleBuild.new if @tree_generation != build_gen
          view.def_map = candidate
          built = candidate
        ensure
          view.building = nil if view.building.same?(gate)
          gate.close
        end
        if map = built
          touch_non_project_view(view)
          return map
        end
      end
    end

    private def touch_non_project_view(view : View) : Nil
      return if view.same?(@project_view) || @max_non_project_views <= 0
      @non_project_lru.delete(view)
      @non_project_lru << view
      evict_idle_views
    end

    # Drops DefMaps of idle (no open editor buffer) non-project views past
    # `max_non_project_views`, oldest first. Prefers evicting loose/nested/
    # library views before grouped spec views.
    def evict_idle_views : Nil
      return if @max_non_project_views <= 0
      while @non_project_lru.size > @max_non_project_views
        idx = @non_project_lru.index { |v| !spec_view_instance?(v) && !view_has_open_file?(v) } ||
              @non_project_lru.index { |v| !view_has_open_file?(v) }
        break unless idx
        evicted = @non_project_lru.delete_at(idx)
        evicted.def_map = nil
      end
    end

    private def spec_view_instance?(view : View) : Bool
      @spec_views.each_value.any?(&.same?(view))
    end

    private def view_has_open_file?(view : View) : Bool
      files = view.files || return false
      @vfs.each_open_id do |id|
        return true if files.includes?(id)
      end
      false
    end

    private def view_roots(view : View) : Array(FileId)
      roots = view.roots.empty? ? project_roots : view.roots
      if p = @project.prelude
        pid = id_of(p)
        roots = [pid] + roots.reject { |r| r == pid }
      end
      roots
    end

    # Returns a fresh `DefMapBuilder` configured with this index's flags,
    # crystal version, file readers, and stdlib predicate for read-only
    # on-demand macro expansion previews.
    def preview_builder : Semantics::DefMapBuilder
      make_builder
    end

    private def make_builder(*, on_yield : Proc(Nil)? = nil) : Semantics::DefMapBuilder
      adapter = @cache_adapter
      persistent_lookup = if adapter
                            ->(key : Semantics::ExpansionCache::Key, validator : Array(Semantics::HostRead) -> Bool) do
                              adapter.lookup_expansion(
                                key,
                                validator,
                                ->(id : FileId) { file_path_for(id) },
                                ->(path : String) { id_of(path) },
                              ).as(Semantics::ExpansionCache::Entry?)
                            end
                          end
      persistent_record = if adapter
                            ->(key : Semantics::ExpansionCache::Key, entry : Semantics::ExpansionCache::Entry) do
                              adapter.record_expansion(
                                key,
                                entry,
                                ->(id : FileId) { file_path_for(id) },
                              )
                            end
                          end
      Semantics::DefMapBuilder.new(
        flags: @project.flags,
        crystal_version: @project.crystal_version,
        cache: @expansion_cache,
        file_tree: ->(id : FileId) { @entries[id]?.try(&.items) },
        file_path: ->(id : FileId) { file_path_for(id) },
        file_text: ->(id : FileId) { current_text(id) },
        resolve_require: ->(req : String, from_path : String) { resolve_require_ids(req, from_path) },
        stdlib_file: ->(id : FileId) { stdlib_file?(id) },
        absent_stdlib_env: @project.absent_stdlib_env,
        persistent_lookup: persistent_lookup,
        persistent_record: persistent_record,
        max_expansions: @max_expansions,
        max_finished_hooks: @max_finished_hooks,
        max_expansion_time: @max_expansion_time,
        on_failure: @on_expansion_failure,
        on_yield: on_yield,
        yield_interval: @build_yield_interval,
        stdout_io: @macro_stdout_io,
      )
    end

    private def file_path_for(id : FileId) : String?
      return nil if id == Semantics::DefMapBuilder::VIRTUAL_FILE_ID
      @entries[id]?.try(&.path) || VFS.path_for(@vfs.uri(id))
    end

    private def current_text(id : FileId) : String?
      if state = @vfs.file?(@vfs.uri(id))
        return state.text
      end
      path = @entries[id]?.try(&.path) || VFS.path_for(@vfs.uri(id)) || return nil
      File.file?(path) ? File.read(path) : nil
    rescue IO::Error | File::Error
      nil
    end

    # True when `require "req"` in *from_path* resolves to an existing file
    # or glob directory in this project (or an enclosing nested project's `lib/`).
    def require_found?(req : String, from_path : String) : Bool
      return true if @project.resolver.found?(req, from_path)
      return false if req.starts_with?('.')
      if nested = Project.find_root(from_path, file_exists: @project.file_exists)
        if nested != @project.root
          nested_lib = File.join(nested, "lib")
          if @project.dir_exists.call(nested_lib)
            r = RequireResolver.new([nested_lib], file_exists: @project.file_exists, dir_exists: @project.dir_exists)
            r.unsaved = @project.resolver.unsaved
            return true if r.found?(req, from_path)
          end
        end
      end
      false
    end

    private def resolve_require_ids(req : String, from_path : String) : Array(FileId)
      paths = @entries[id_of(from_path)]?.try(&.resolved_requires[req]?) ||
              @project.resolver.resolve(req, from_path)
      return [] of FileId if paths.empty?
      missing = paths.reject { |p| @entries.has_key?(id_of(p)) }
      load_missing(missing) unless missing.empty?
      paths.map { |p| id_of(p) }
    end

    # Prelude closure plus the view's roots' closure.
    private def files_of(view : View) : Set(FileId)
      if existing = view.files
        return existing
      end
      roots = view.roots.empty? ? project_roots : view.roots
      @project.prelude.try { |p| roots = [id_of(p)] + roots }
      files = closure(roots)
      set_view_files(view, files)
      files
    end

    private def set_view_files(view : View, files : Set(FileId)) : Nil
      if old = view.files
        return if old.same?(files)
        old.each do |id|
          if set = @view_deps[id]?
            set.delete(view)
            @view_deps.delete(id) if set.empty?
          end
        end
      end
      view.files = files
      files.each do |id|
        (@view_deps[id] ||= Set(View).new) << view
      end
    end

    private def clear_view_files(view : View) : Nil
      if old = view.files
        old.each do |id|
          if set = @view_deps[id]?
            set.delete(view)
            @view_deps.delete(id) if set.empty?
          end
        end
      end
      view.files = nil
    end

    private def invalidate_view(view : View) : Bool
      had_map = !view.def_map.nil?
      view.def_map = nil
      clear_view_files(view)
      @non_project_lru.delete(view)
      had_map
    end

    private def spec_path?(path : String?) : Bool
      return false unless path
      root = Project.find_root(path) || @project.root
      path.starts_with?(File.join(root, "spec") + "/")
    end

    # Invalidates only views that depend on *file* (plus `@library_view` if
    # present, affected spec groups, and any project/nested root view that
    # newly owns *file*). Returns true if at least one view with a built
    # `DefMap` was invalidated.
    private def invalidate_views_for(file : FileId, old_entry : Entry?, new_entry : Entry?) : Bool
      invalidated_live = false

      if deps = @view_deps[file]?
        deps.to_a.each do |v|
          invalidated_live = true if invalidate_view(v)
        end
      end

      each_view do |v|
        if v.def_map && v.files.nil?
          invalidated_live = true if invalidate_view(v)
        end
      end

      if lv = @library_view
        invalidated_live = true if invalidate_view(lv)
        @library_view = nil
      end

      reqs_changed = old_entry.nil? || new_entry.nil? || old_entry.requires != new_entry.requires
      old_path = old_entry.try(&.path)
      new_path = new_entry.try(&.path)
      if reqs_changed && (spec_path?(old_path) || spec_path?(new_path))
        path_for_root = new_path || old_path.not_nil!
        root = Project.find_root(path_for_root) || @project.root
        @helper_groups.delete(root)
        @support_views.clear

        old_group = old_entry.try { |e| spec_group(e) }
        new_group = new_entry.try { |e| spec_group(e) }
        if !path_for_root.ends_with?("_spec.cr")
          @spec_views.keys.each do |g|
            next unless g[0] == root
            if sv = @spec_views.delete(g)
              invalidated_live = true if invalidate_view(sv)
            end
          end
        else
          {old_group, new_group}.each do |g|
            next unless g
            if sv = @spec_views.delete(g)
              invalidated_live = true if invalidate_view(sv)
            end
          end
        end
      end

      if old_entry.nil? && new_entry
        sub = Project.find_root(new_entry.path)
        if sub && sub != @project.root
          if nv = @nested_views[sub]?
            nested = Project.new(sub, [] of String, nil, nil, @project.target_triple)
            if nested.program_roots.includes?(new_entry.path)
              invalidated_live = true if invalidate_view(nv)
            end
          end
        elsif new_entry.path.starts_with?(@project.root.rchop('/') + "/")
          if project_roots.includes?(file)
            invalidated_live = true if invalidate_view(@project_view)
          end
        end
      end

      if reqs_changed
        if fv = @file_views.delete(file)
          invalidated_live = true if invalidate_view(fv)
        end
      end

      invalidated_live
    end

    private def project_roots : Array(FileId)
      @project.program_roots.map { |p| id_of(p) }
    end

    private def closure(roots : Array(FileId)) : Set(FileId)
      seen = Set(FileId).new
      queue = roots.dup
      while id = queue.pop?
        next unless seen.add?(id)
        @entries[id]?.try &.requires.each { |r| queue << id_of(r) }
      end
      seen
    end

    private def id_of(path : String) : FileId
      @vfs.id_for(VFS.uri_for(path))
    end

    # Drops every DefMap and view closure (declarations or requires
    # changed somewhere). When *reason* is given, records the non-edit
    # invalidation in the index's telemetry counters and ring buffer.
    def invalidate_maps(reason : UpdateReason? = nil, file_path : String? = nil) : Nil
      @tree_generation &+= 1_u64
      @project_view.def_map = nil
      @project_view.files = nil
      @file_views.clear
      @nested_views.each_value { |v| v.def_map = nil; v.files = nil }
      @library_view = nil
      @spec_views.clear
      @helper_groups.clear
      @support_views.clear
      @non_project_lru.clear
      @view_deps.clear
      record_update_outcome(reason, file_path, nil, false) if reason
    end

    def update_reason_counts : Hash(String, Int64)
      result = {} of String => Int64
      UpdateReason.each do |r|
        count = @update_reason_counts[r]
        result[r.snake_name] = count if count > 0
      end
      result
    end

    def recent_invalidations : Array(InvalidationEvent)
      @invalidation_events.to_a
    end

    def reset_perf_telemetry : Nil
      @update_reason_counts.clear
      @invalidation_events.clear
    end

    private def record_update_outcome(reason : UpdateReason, file_path : String?, detail : String?, has_error : Bool) : Nil
      @update_reason_counts[reason] = @update_reason_counts[reason] + 1_i64
      @last_update_reason = reason
      @last_update_detail = detail
      return unless reason.rebuild?
      @invalidation_events.shift if @invalidation_events.size >= MAX_INVALIDATION_EVENTS
      @invalidation_events << InvalidationEvent.new(
        file: relative_display_path(file_path),
        reason: reason,
        detail: detail,
        has_error: has_error,
        timestamp_ms: Time.utc.to_unix_ms,
      )
    end

    private def relative_display_path(path : String?) : String?
      return nil unless path
      root = @project.root
      prefix = root.ends_with?('/') ? root : root + "/"
      path.starts_with?(prefix) ? path[prefix.size..] : path
    end

    private def classify_early_cutoff_reject(reject : Semantics::DefMapBuilder::EarlyCutoffReject) : {UpdateReason, String?}
      case reject
      in .none?
        {UpdateReason::RebuildEarlyCutoffRejected, nil}
      in .macro_call_missing?, .macro_call_doc_changed?, .macro_call_changed?, .macro_call_added?,
         .inline_macro_changed?, .expansion_root_mismatch?, .expansion_side_effect?,
         .expansion_failed?, .expansion_reads_changed?, .expansion_parse_error?,
         .expansion_output_changed?, .nested_macro_call_changed?
        {UpdateReason::RebuildMacroCallChanged, reject.snake_name}
      in .requires_changed?
        {UpdateReason::RebuildRequiresChanged, reject.snake_name}
      in .reflected_def_body?
        {UpdateReason::RebuildReflectedBody, reject.snake_name}
      in .decl_changed?, .mixins_changed?, .def_reordered?, .structure_mismatch?
        {UpdateReason::RebuildDeclChanged, reject.snake_name}
      in .attached_fact?, .method_added_hook?, .suppressed_or_shadowed_range?,
         .method_reflection_read?, .class_def_macro_collision?, .compiler_facts?
        {UpdateReason::RebuildDefGuard, reject.snake_name}
      in .fingerprint_unchanged?
        {UpdateReason::RebuildEarlyCutoffRejected, reject.snake_name}
      end
    end

    private def tree_positions_equal?(a : Items::ItemTree, b : Items::ItemTree) : Bool
      return false unless items_positions_equal?(a.items, b.items)
      return false unless ranges_equal?(a.requires, b.requires)
      return false unless ranges_equal?(a.mixins, b.mixins)
      return false unless ranges_equal?(a.macro_calls, b.macro_calls)
      ranges_equal?(a.inline_macros, b.inline_macros)
    end

    private def items_positions_equal?(a : Array(Items::Item), b : Array(Items::Item)) : Bool
      return false unless a.size == b.size
      a.each_with_index do |ai, i|
        bi = b[i]
        return false unless ai.range == bi.range && ai.name_range == bi.name_range
        if (asig = ai.signature) && (bsig = bi.signature)
          return false unless asig.params.size == bsig.params.size
          asig.params.each_with_index do |ap, j|
            return false unless ap.range == bsig.params[j].range
          end
        end
        return false unless ranges_equal?(ai.mixins, bi.mixins)
        return false unless ranges_equal?(ai.macro_calls, bi.macro_calls)
        return false unless ranges_equal?(ai.inline_macros, bi.inline_macros)
        return false unless items_positions_equal?(ai.children, bi.children)
      end
      true
    end

    private def ranges_equal?(a, b) : Bool
      return false unless a.size == b.size
      a.each_with_index do |x, i|
        return false unless x.range == b[i].range
      end
      true
    end

    def entry?(file : FileId) : Entry?
      @entries[file]?
    end

    # Entry of the file at absolute *path*, if indexed.
    def entry_for_path?(path : String) : Entry?
      @entries[@vfs.id_for(VFS.uri_for(path))]?
    end

    def size : Int32
      @entries.size
    end

    def each_entry(& : FileId, Entry ->) : Nil
      @entries.each { |id, e| yield id, e }
    end

    # Where the last `#load` spent its time (wall clock). `index` is the
    # work-queue phase: parse, lower, require resolution and word sets on
    # the workers, entries added on the calling fiber.
    record LoadStats, files : Int32 = 0, walk : Time::Span = Time::Span.zero,
      index : Time::Span = Time::Span.zero, trim : Time::Span = Time::Span.zero,
      total : Time::Span = Time::Span.zero

    getter load_stats = LoadStats.new

    # What a worker produces for one file. `words` is nil for library files
    # (not searched for references). `cache_token` is opaque adapter state
    # committed on the indexing fiber.
    record Loaded, path : String, entry : Entry?, words : Set(UInt64)?,
      cache_token : CacheAdapter::CommitToken? = nil

    # Indexes the prelude closure and workspace files from disk, then their
    # require closure, on *workers* threads. A shared work queue: each
    # file's resolved requires are queued as soon as it is done, so workers
    # never wait for a whole round.
    def load(workers : Int32 = default_workers, on_file : (Int32 -> Nil)? = nil) : Nil
      start = Time.instant
      roots = [] of String
      walk = Time.measure { roots = @project.source_files }
      @project.prelude.try { |p| roots.unshift(p) }
      t = Time.instant
      count = 0
      index_files(roots, workers, keep_open: true) do
        count += 1
        on_file.try &.call(count)
      end
      index = t.elapsed
      invalidate_maps(UpdateReason::InvalidateInitialLoad)
      trim = Time.measure { Opal::Memory.trim } # parse workers' freed trees (see Memory)
      flush_cache
      @load_stats = LoadStats.new(count, walk, index, trim, start.elapsed)
      Log.info { "indexed #{@entries.size} files" }
    end

    # Indexes *roots* and their require closure, skipping files already
    # indexed. With *keep_open*, an open buffer's existing entry wins over
    # the disk text. Yields once per added entry.
    private def index_files(roots : Array(String), workers : Int32, keep_open : Bool, & : ->) : Nil
      seen = Set(String).new
      todo = [] of String
      roots.each { |p| todo << p if seen.add?(p) }
      add = ->(l : Loaded) do
        entry = l.entry || return
        record_cached(l, entry)
        id = @vfs.id_for(VFS.uri_for(l.path))
        # An open buffer is authoritative; keep its entry.
        return if keep_open && @entries[id]? && @vfs.open?(VFS.uri_for(l.path))
        @entries[id] = entry
        if w = l.words
          @words[id] = w
        else
          @words.delete(id)
        end
        entry.requires.each { |r| todo << r if seen.add?(r) && !@entries.has_key?(id_of(r)) }
        nil
      end
      Platform::Parallel.work_queue(
        "opal-index",
        workers,
        next_item: -> { todo.shift? },
        acquire: -> { Syntax::Parser.checkout },
        release: ->(parser : Syntax::Parser) { Syntax::Parser.checkin(parser) },
        work: ->(parser : Syntax::Parser, path : String) { load_file(parser, path) },
      ) do |loaded|
        add.call(loaded)
        yield
      end
    end

    # Reads, parses and lowers one file, resolves its requires and collects
    # its words. Runs on workers: touches only its arguments and read-only
    # project state (resolver, flags, CRYSTAL_PATH).
    private def load_file(parser : Syntax::Parser, path : String) : Loaded
      if (seed = @seed) && (s = seed[path]?) && library_path?(path)
        info = File.info(path)
        if info.size == s[0] && Index.mtime(info) == s[1]
          @seed_hits.add(1)
          token = @cache_adapter.try(&.on_seed_hit(path, s[0], s[1], s[2]))
          return Loaded.new(path, make_entry(path, s[2], disk_stamp: {s[0], s[1]}), nil, token)
        end
      end
      if adapter = @cache_adapter
        parsed_hash = nil.as(UInt64?)
        items, words, did_parse, token = adapter.load_file(
          path,
          library_path?(path),
          ->(text : String) {
            parsed_hash = StableHash.hash(text)
            parse_and_lower(parser, text)
          },
          ->(text : String) { Index.words(text) },
        )
        @parsed.add(1) if did_parse
        stamp = File.info?(path).try { |i| {i.size.to_i64, Index.mtime(i)} }
        return Loaded.new(path, make_entry(path, items, text_hash: parsed_hash, disk_stamp: stamp), words, token)
      end
      @parsed.add(1)
      info = File.info?(path)
      stamp = info.try { |i| {i.size.to_i64, Index.mtime(i)} }
      text = File.read(path)
      words = library_path?(path) ? nil : Index.words(text)
      Loaded.new(path, make_entry(path, parse_and_lower(parser, text), text_hash: StableHash.hash(text), disk_stamp: stamp), words)
    rescue ex : IO::Error | File::Error
      Log.warn { "cannot read #{path}: #{ex.message}" }
      Loaded.new(path, nil, nil)
    rescue ex
      Log.error(exception: ex) { "failed to index #{path}" }
      Loaded.new(path, nil, nil)
    end

    protected def self.mtime(info : File::Info) : Int64
      info.modification_time.to_unix_ns.to_i64
    end

    private def parse_and_lower(parser : Syntax::Parser, text : String) : Items::ItemTree
      tree = parser.parse(text)
      begin
        Items::Lower.lower(tree)
      ensure
        tree.dispose
      end
    end

    # Hands a loaded file to its cache layer (indexing fiber only).
    private def record_cached(l : Loaded, entry : Entry) : Nil
      if (adapter = @cache_adapter) && (token = l.cache_token)
        adapter.commit(token, entry.items, l.words)
      end
    end

    # Writes cache entries of files indexed since the last flush (after
    # `#load`, and at shutdown for files indexed later).
    def flush_cache : Nil
      @cache_adapter.try(&.flush)
    end

    # Writes newly persisted depth-0 macro expansion packs (after the
    # initial `#def_map` build).
    def flush_expansion_cache : Nil
      @cache_adapter.try(&.flush_expansions)
    end

    # True when *state* is already indexed with identical content and no
    # unsaved-buffer membership change, so an initial `didOpen` needs neither
    # re-lowering nor summary invalidation.
    def unchanged_for_open?(state : FileState) : Bool
      entry = @entries[state.id]? || return false
      return false if @project.resolver.unsaved.includes?(entry.path)
      path = VFS.path_for(state.uri)
      return false unless path && path == entry.path && File.file?(path)
      h = StableHash.hash(state.text)
      if eh = entry.text_hash
        return eh == h
      end
      stamp = entry.disk_stamp || return false
      info = File.info?(path) || return false
      return false unless info.file? && info.size.to_i64 == stamp[0] && Index.mtime(info) == stamp[1]
      return false unless info.size.to_i64 == state.text.bytesize.to_i64
      return false unless File.read(path) == state.text
      @entries[state.id] = entry.copy_with(text_hash: h)
      true
    rescue File::Error | IO::Error
      false
    end

    def record_unchanged_open(state : FileState) : Nil
      path = VFS.path_for(state.uri) || state.uri
      record_update_outcome(UpdateReason::Unchanged, path, nil, state.tree.has_error?)
    end

    # Re-lowers an open/changed file from its current VFS state. Returns true
    # when declarations changed (DefMap invalidated).
    def update(state : FileState) : Bool
      update_with_changes(state)[0]
    end

    # Like `#update`, and also returns any plain-`def` in-place changes so
    # `IDE::Typing#invalidate_summaries` can invalidate affected callers
    # without discarding the `Typing`.
    def update_with_changes(state : FileState) : {Bool, Semantics::DefMapBuilder::DefChanges?}
      @tree_generation &+= 1_u64
      # An open buffer with no disk file counts as an existing file for
      # requires: update the resolver's set before this file's own
      # requires are computed, and re-resolve the other entries once the
      # entry is stored (below).
      unsaved_changed = sync_unsaved(state)
      path = VFS.path_for(state.uri) || state.uri
      @words[state.id] = Index.words(state.text) unless library_path?(path)
      text_hash = StableHash.hash(state.text)
      items = Items::Lower.lower(state.tree)
      entry = make_entry(path, items, text_hash: text_hash)
      old = @entries[state.id]?
      has_error = state.tree.has_error?
      fp_changed = old.nil? || old.fingerprint != entry.fingerprint
      # A reflected def body is not part of the item fingerprint. Compare
      # the tracked source text (ranges moved with the new items) before
      # the positions-only path. Untracked body edits stay on that path.
      reflected_changed = !fp_changed && !old.nil? && reflected_def_bodies_changed?(state.id, state.text, old.items, items)
      changed = fp_changed || reflected_changed
      def_changes = nil.as(Semantics::DefMapBuilder::DefChanges?)
      reason = UpdateReason::Unchanged
      detail = nil.as(String?)
      if changed
        if old && !unsaved_changed
          cutoff_changes = Semantics::DefMapBuilder::DefChanges.new
          if try_dangling_member_cutoff(state, path, old, def_changes: cutoff_changes)
            record_update_outcome(UpdateReason::DanglingCutoff, path, nil, has_error)
            return {false, cutoff_changes.empty? ? nil : cutoff_changes}
          end
          if reflected_changed
            reason = UpdateReason::RebuildReflectedBody
          elsif entry.requires != old.requires
            reason = UpdateReason::RebuildRequiresChanged
          else
            ok, ec_reason, ec_detail = try_early_cutoff(state, path, old, items, entry, def_changes: cutoff_changes)
            if ok
              record_update_outcome(ec_reason, path, nil, has_error)
              return {false, cutoff_changes.empty? ? nil : cutoff_changes}
            end
            reason = ec_reason
            detail = ec_detail
          end
          @entries[state.id] = entry
          invalidate_views_for(state.id, old, entry)
          load_missing(entry.requires)
        elsif old.nil?
          @entries[state.id] = entry
          load_missing(entry.requires)
          invalidated_live = invalidate_views_for(state.id, nil, entry)
          if !unsaved_changed && !invalidated_live
            record_update_outcome(UpdateReason::NewEntryIsolated, path, nil, has_error)
            return {false, nil}
          end
          reason = UpdateReason::RebuildNewEntry
        else
          reason = UpdateReason::RebuildUnsavedChanged
          @entries[state.id] = entry
          invalidate_views_for(state.id, old, entry)
          load_missing(entry.requires)
        end
      else
        # Same declarations, possibly moved by a body edit: the DefMap's
        # sites share the old items, so move those (no rebuild).
        old = old.not_nil!
        positions_moved = !tree_positions_equal?(old.items, items)
        each_map do |m|
          remap_reflected_def_bodies(m, state.id, old.items, items)
          Semantics::DefMapBuilder.shift_expansions(m, state.id, old.items, items)
        end
        old.items.move_to(items)
        @entries[state.id] = Entry.new(path, old.items, old.fingerprint, old.structural_fingerprint, entry.requires, entry.resolved_requires, text_hash: text_hash)
        # The fingerprint covers the require strings, not what they
        # resolve to: new targets (an appeared file, an opened buffer)
        # still invalidate the maps.
        if entry.requires != old.requires || (positions_moved && has_macro_diagnostics_in_live_maps?(state.id))
          invalidate_views_for(state.id, old, entry)
          load_missing(entry.requires) if entry.requires != old.requires
          changed = true
          reason = entry.requires != old.requires ? UpdateReason::RebuildRequiresChanged : UpdateReason::RebuildDeclChanged
        else
          each_map(&.positions_changed)
          reason = positions_moved ? UpdateReason::PositionsOnly : UpdateReason::Unchanged
        end
      end
      if unsaved_changed && rerequire_entries(record: false)
        changed = true
        reason = UpdateReason::RebuildUnsavedChanged unless reason.rebuild?
      end
      record_update_outcome(reason, path, detail, has_error)
      {changed, def_changes}
    end

    # Attempts local early cutoff for edits that changed only macro-call text
    # (e.g. typing inside a `def` body inside a DSL macro block) or only
    # non-macro calls / plain `def`s: updates every live DefMap containing
    # *state.id* in place when safe.
    private def try_early_cutoff(
      state : FileState,
      path : String,
      old : Entry,
      new_items : Items::ItemTree,
      new_entry : Entry,
      *,
      text : String = state.text,
      def_changes : Semantics::DefMapBuilder::DefChanges? = nil,
    ) : {Bool, UpdateReason, String?}
      live_maps = [] of Semantics::DefMap
      each_view do |v|
        map = v.def_map || next
        files = v.files
        next if files && !files.includes?(state.id)
        live_maps << map
      end
      return {false, UpdateReason::RebuildNoLiveMap, nil} if live_maps.empty?

      builder = make_builder
      if old.structural_fingerprint != new_entry.structural_fingerprint
        plans = [] of Semantics::DefMapBuilder::InPlaceDefPlan
        live_maps.each do |map|
          plan = builder.prepare_non_macro_or_def_update(map, state.id, old.items, new_items, text)
          unless plan
            reason, detail = classify_early_cutoff_reject(builder.last_reject)
            return {false, reason, detail}
          end
          plans << plan
        end
        Semantics::DefMapBuilder.apply_tree_splice(old.items, new_items, plans.first)
        plans.each do |plan|
          Semantics::DefMapBuilder.apply_def_map_plan(plan, def_changes)
          remap_reflected_def_bodies_with_pairs(plan.def_map, state.id, plan.statement_pairs)
        end
        @entries[state.id] = Entry.new(path, old.items, new_entry.fingerprint, new_entry.structural_fingerprint, new_entry.requires, new_entry.resolved_requires, text_hash: new_entry.text_hash)
        return {true, UpdateReason::EarlyCutoffPlainDef, nil}
      end

      live_maps.each do |map|
        unless builder.try_update_in_place(map, state.id, old.items, new_items, text, move_tree: false)
          reason, detail = classify_early_cutoff_reject(builder.last_reject)
          return {false, reason, detail}
        end
      end

      live_maps.each { |map| remap_reflected_def_bodies(map, state.id, old.items, new_items) }
      old.items.move_to(new_items)
      live_maps.each(&.positions_changed)
      @entries[state.id] = Entry.new(path, old.items, new_entry.fingerprint, new_entry.structural_fingerprint, new_entry.requires, new_entry.resolved_requires, text_hash: new_entry.text_hash)
      {true, UpdateReason::EarlyCutoffInPlace, nil}
    end

    # When an incomplete `.` or `::` at the end of a line causes the parser to
    # swallow a following block boundary, declaration, or macro call (even
    # without a syntax error), blanks those operators (keeping byte offsets
    # identical) and checks whether declarations are unchanged or pass early
    # cutoff.
    private def try_dangling_member_cutoff(
      state : FileState,
      path : String,
      old : Entry,
      *,
      def_changes : Semantics::DefMapBuilder::DefChanges? = nil,
    ) : Bool
      sanitized = sanitize_dangling_member_access(state.text, state.tree) || return false
      sanitized_items = Syntax::Parser.with_tree(sanitized) { |tree| Items::Lower.lower(tree) }
      sanitized_entry = make_entry(path, sanitized_items)
      return false unless sanitized_entry.requires == old.requires

      if sanitized_entry.fingerprint == old.fingerprint &&
         !reflected_def_bodies_changed?(state.id, state.text, old.items, sanitized_items)
        each_map do |m|
          remap_reflected_def_bodies(m, state.id, old.items, sanitized_items)
          Semantics::DefMapBuilder.shift_expansions(m, state.id, old.items, sanitized_items)
        end
        old.items.move_to(sanitized_items)
        @entries[state.id] = Entry.new(path, old.items, old.fingerprint, old.structural_fingerprint, sanitized_entry.requires, sanitized_entry.resolved_requires)
        each_map(&.positions_changed)
        return true
      end

      try_early_cutoff(state, path, old, sanitized_items, sanitized_entry, text: sanitized, def_changes: def_changes)[0]
    end

    private def sanitize_dangling_member_access(text : String, tree : Syntax::Tree) : String?
      n = text.bytesize
      return nil if n == 0

      edits = [] of {Int32, Int32}
      line_start = 0
      while line_start < n
        line_end = text.byte_index('\n'.ord.to_u8, line_start) || n
        p = line_end - 1
        while p >= line_start && text.byte_at(p).in?('\r'.ord.to_u8, ' '.ord.to_u8, '\t'.ord.to_u8)
          p -= 1
        end
        if p >= line_start
          cand = if text.byte_at(p) == '.'.ord && (p == line_start || text.byte_at(p - 1) != '.'.ord)
                   {p, 1}
                 elsif p > line_start && text.byte_at(p) == ':'.ord && text.byte_at(p - 1) == ':'.ord &&
                       (p - 1 == line_start || text.byte_at(p - 2) != ':'.ord)
                   {p - 1, 2}
                 end
          if cand
            pos, width = cand
            edits << cand unless protected_syntax_at?(tree, pos, width)
          end
        end
        line_start = line_end + 1
      end

      return nil if edits.empty?

      String.new(n) do |buf|
        buf.copy_from(text.to_unsafe, n)
        edits.each do |(pos, width)|
          width.times { |k| buf[pos + k] = ' '.ord.to_u8 }
        end
        {n, n}
      end
    end

    private def protected_syntax_at?(tree : Syntax::Tree, pos : Int32, width : Int32) : Bool
      node = tree.root.descendant(pos.to_u32, (pos + width).to_u32)
      while n = node
        case n.kind
        when .string_node?, .heredoc_body?, .regex_node?, .command?, .symbol_node?,
             .char_node?, .comment?, .macro_def?, .macro_expression?,
             .macro_statement?, .macro_for?, .macro_if?, .macro_unless?,
             .macro_begin?, .macro_content?, .macro_verbatim?
          return true
        end
        node = n.parent
      end
      false
    end

    # Removes a file (deleted from disk).
    def remove(file : FileId) : Nil
      @tree_generation &+= 1_u64
      @words.delete(file)
      if removed = @entries.delete(file)
        invalidate_maps(UpdateReason::InvalidateFileRemoved, removed.path)
      end
      drop_unsaved(file)
    end

    # Keeps `resolver.unsaved` at the open buffers without a disk file.
    # True when membership changed (callers then re-resolve requires).
    private def sync_unsaved(state : FileState) : Bool
      path = VFS.path_for(state.uri) || return false
      unsaved = @project.resolver.unsaved
      member = state.overlay? && !File.file?(path)
      return false if unsaved.includes?(path) == member
      @project.resolver.unsaved = member ? unsaved.dup.add(path) : unsaved.dup.tap(&.delete(path))
      true
    end

    # *file* (just closed or deleted) is no longer an unsaved buffer.
    private def drop_unsaved(file : FileId) : Nil
      path = VFS.path_for(@vfs.uri(file)) || return
      unsaved = @project.resolver.unsaved
      return unless unsaved.includes?(path)
      @project.resolver.unsaved = unsaved.dup.tap(&.delete(path))
      rerequire_entries
    end

    # Recomputes `Entry#requires` of every workspace file (the resolver's
    # unsaved set changed what requires resolve to). Entries keep their
    # items and fingerprint; new targets are indexed.
    private def rerequire_entries(*, record : Bool = true) : Bool
      changed = [] of String
      found = false
      @entries.each do |id, e|
        next if library_path?(e.path)
        reqs = [] of String
        resolved = {} of String => Array(String)
        e.items.requires.each do |r|
          next if Items::Cond.all(r.conditions, @project.flags) == false
          targets = @project.resolver.resolve(r.path, e.path)
          resolved[r.path] = targets
          reqs.concat(targets)
        end
        next if reqs == e.requires && resolved == e.resolved_requires
        @entries[id] = Entry.new(e.path, e.items, e.fingerprint, e.structural_fingerprint, reqs, resolved, text_hash: e.text_hash, disk_stamp: e.disk_stamp)
        changed.concat(reqs)
        found = true
      end
      return false unless found
      invalidate_maps(record ? UpdateReason::InvalidateUnsavedRequires : nil)
      load_missing(changed.uniq)
      true
    end

    WORD = /[A-Za-z_][A-Za-z0-9_]*[?!=]?/

    def self.words(text : String) : Set(UInt64)
      set = Set(UInt64).new
      text.scrub.scan(WORD) { |m| set << StableHash.hash(m[0]) }
      set
    end

    # Workspace files whose text contains *word* (open buffers as edited).
    def files_with_word(word : String) : Array(FileId)
      h = StableHash.hash(word)
      found = [] of FileId
      @words.each { |id, set| found << id if set.includes?(h) }
      found
    end

    # The `DefId` of a site, if its item is still in the index.
    def def_id(site : Semantics::Site) : Semantics::DefId?
      tree = @entries[site.file]?.try(&.items) || return nil
      Semantics::DefId.of(site.file, tree, site.item)
    end

    # The item a `DefId` names, if the file still has it.
    def item(id : Semantics::DefId) : Items::Item?
      @entries[id.file]?.try { |e| id.item_in(e.items) }
    end

    # Views with a built DefMap, by kind (debugging / probes).
    def view_stats : Hash(String, Int32)
      h = Hash(String, Int32).new(0)
      h["project"] += 1 if @project_view.def_map
      @file_views.each_value { |v| h["file"] += 1 if v.def_map }
      @nested_views.each_value { |v| h["nested"] += 1 if v.def_map }
      @spec_views.each_value { |v| h["spec"] += 1 if v.def_map }
      h["library"] += 1 if @library_view.try(&.def_map)
      h
    end

    # Workspace files belonging to the project view or a grouped spec view.
    # Excludes library files and standalone loose files (scripts, probes,
    # fixtures without shard.yml) so background warm-up does not instantiate
    # dozens of single-file DefMaps and IDE::Typings.
    def warmup_files : Array(String)
      proj = files_of(@project_view)
      result = [] of String
      @entries.each do |id, entry|
        next if library_path?(entry.path)
        if proj.includes?(id) || !spec_group(entry).nil? || !spec_view_containing(id, entry).nil?
          result << entry.path
        end
      end
      result
    end

    def memory_stats
      words_total = 0_i64
      @words.each_value { |s| words_total += s.size }
      built = [] of NamedTuple(
        kind: String,
        files: Int32,
        types: Int32,
        member_sites: Int32,
        attached_facts: Int32,
        reflected_def_bodies: Int32,
        constant_values: Int32,
        ancestors_cache: Int32,
        expansions: Int32,
        expansion_cached_trees: Int32,
        expansion_text_bytes: Int64,
      )
      add_view = ->(kind : String, v : View) do
        if m = v.def_map
          ms = m.memory_stats
          built << {
            kind:                   kind,
            files:                  v.files.try(&.size) || 0,
            types:                  ms[:types],
            member_sites:           ms[:member_sites],
            attached_facts:         ms[:attached_facts],
            reflected_def_bodies:   ms[:reflected_def_bodies],
            constant_values:        ms[:constant_values],
            ancestors_cache:        ms[:ancestors_cache],
            expansions:             ms[:expansions],
            expansion_cached_trees: ms[:expansion_cached_trees],
            expansion_text_bytes:   ms[:expansion_text_bytes],
          }
        end
      end
      add_view.call("project", @project_view)
      @spec_views.each_value { |v| add_view.call("spec", v) }
      @file_views.each_value { |v| add_view.call("file", v) }
      @nested_views.each_value { |v| add_view.call("nested", v) }
      @library_view.try { |v| add_view.call("library", v) }

      {
        root:            @project.root,
        entries:         @entries.size,
        words_files:     @words.size,
        words_total:     words_total,
        rebuilds:        @rebuilds,
        view_stats:      view_stats,
        expansion_cache: {
          entries:         @expansion_cache.size,
          total_bytes:     @expansion_cache.total_bytes,
          hits:            @expansion_cache.hits,
          misses:          @expansion_cache.misses,
          persistent_hits: @expansion_cache.persistent_hits,
        },
        built_def_maps: built,
        store_cache:    @cache_adapter.try(&.store_memory_stats),
        local_cache:    @cache_adapter.try(&.local_memory_stats),
      }
    end

    # Sum of `BuildStats` over every view with a built DefMap. Views whose
    # map is still lazy contribute nothing.
    def def_map_stats : Semantics::BuildStats
      total = Semantics::BuildStats::ZERO
      @project_view.def_map.try { |m| total += m.stats }
      @file_views.each_value { |v| v.def_map.try { |m| total += m.stats } }
      @nested_views.each_value { |v| v.def_map.try { |m| total += m.stats } }
      @spec_views.each_value { |v| v.def_map.try { |m| total += m.stats } }
      @library_view.try(&.def_map).try { |m| total += m.stats }
      total
    end

    # True while *map* is the current DefMap of some view.
    def live_map?(map : Semantics::DefMap) : Bool
      each_map { |m| return true if m.same?(map) }
      false
    end

    # True when *map* is the live DefMap of a view whose file closure includes *file*.
    def map_contains_file?(map : Semantics::DefMap, file : FileId) : Bool
      each_view do |v|
        if v.def_map.try(&.same?(map))
          files = v.files
          return files.nil? || files.includes?(file)
        end
      end
      false
    end

    # True when a live DefMap reflected a `def` in *file* and that def's
    # source text (at the range it moved to) no longer matches.
    private def reflected_def_bodies_changed?(file : FileId, text : String, old_items : Items::ItemTree, new_items : Items::ItemTree) : Bool
      tracked = {} of TextRange => UInt64
      each_map do |map|
        bodies = map.reflected_def_bodies[file]? || next
        bodies.each { |range, hash| tracked[range] = hash }
      end
      return false if tracked.empty?

      moved = {} of TextRange => TextRange
      old_items.items.each_with_index do |item, i|
        if neu = new_items.items[i]?
          collect_moved_ranges(item, neu, moved)
        end
      end

      tracked.each do |old_range, hash|
        # A yielded def can have a real source range without a corresponding
        # item in the file's tree. Its old offset alone cannot prove it moved
        # to an identical slice.
        new_range = moved[old_range]? || return true
        return true if new_range.end > text.bytesize
        slice = text.byte_slice(new_range.start, new_range.size)
        return true if StableHash.hash(slice) != hash
      end
      false
    end

    # A positions-only edit moves a reflected def without changing its
    # body. The next edit inside that body is matched by the new range.
    private def remap_reflected_def_bodies(map : Semantics::DefMap, file : FileId, old_items : Items::ItemTree, new_items : Items::ItemTree) : Nil
      bodies = map.reflected_def_bodies[file]? || return
      return if bodies.empty?
      moved = {} of TextRange => TextRange
      old_items.items.each_with_index do |item, i|
        if neu = new_items.items[i]?
          collect_moved_ranges(item, neu, moved)
        end
      end
      updated = {} of TextRange => UInt64
      bodies.each do |range, hash|
        updated[moved[range]? || range] = hash
      end
      map.reflected_def_bodies[file] = updated
    end

    private def remap_reflected_def_bodies_with_pairs(
      map : Semantics::DefMap,
      file : FileId,
      pairs : Array({TextRange, TextRange}),
    ) : Nil
      bodies = map.reflected_def_bodies[file]? || return
      return if bodies.empty?
      moved = pairs.to_h
      updated = {} of TextRange => UInt64
      bodies.each do |range, hash|
        updated[moved[range]? || range] = hash
      end
      map.reflected_def_bodies[file] = updated
    end

    private def collect_moved_ranges(old_item : Items::Item, new_item : Items::Item, moved : Hash(TextRange, TextRange)) : Nil
      moved[old_item.range] = new_item.range
      old_item.children.each_with_index do |child, i|
        if neu = new_item.children[i]?
          collect_moved_ranges(child, neu, moved)
        end
      end
    end

    private def each_view(& : View ->) : Nil
      yield @project_view
      @file_views.each_value { |v| yield v }
      @nested_views.each_value { |v| yield v }
      @library_view.try { |v| yield v }
      @spec_views.each_value { |v| yield v }
    end

    private def each_map(& : Semantics::DefMap ->) : Nil
      each_view { |v| v.def_map.try { |m| yield m } }
    end

    private def has_macro_diagnostics_in_live_maps?(file : FileId) : Bool
      found = false
      each_map { |m| found = true if m.macro_diagnostics.has_key?(file) }
      found
    end

    # Text of a file as the compiler saw it, unless an open buffer differs
    # (then compiler locations may not match the indexed declarations).
    private def saved_text(path : String) : String?
      return nil unless File.file?(path)
      text = File.read(path)
      if (state = @vfs.file?(VFS.uri_for(path))) && state.overlay? && state.text != text
        return nil
      end
      text
    end

    # Indexes *paths* and, transitively, what they require.
    private def load_missing(paths : Array(String)) : Nil
      missing = paths.reject { |p| @entries.has_key?(id_of(p)) }
      index_files(missing, 1, keep_open: false) { } unless missing.empty?
    end

    private def make_entry(
      path : String,
      items : Items::ItemTree,
      *,
      text_hash : UInt64? = nil,
      disk_stamp : {Int64, Int64}? = nil,
    ) : Entry
      reqs = [] of String
      resolved = {} of String => Array(String)
      items.requires.each do |r|
        next if Items::Cond.all(r.conditions, @project.flags) == false
        targets = @project.resolver.resolve(r.path, path)
        resolved[r.path] = targets
        reqs.concat(targets)
      end
      Entry.new(path, items, items.fingerprint, items.structural_fingerprint, reqs, resolved, text_hash: text_hash, disk_stamp: disk_stamp)
    end

    private def default_workers : Int32
      Platform::Parallel.default_workers
    end
  end
end
