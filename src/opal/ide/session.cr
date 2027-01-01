require "../workspace/index"
require "../workspace/vfs"
require "./locals"
require "./typing"
require "./syntax_features"
require "./block_form"
require "./analysis"
require "./type_info"
require "./signature_help"
require "./navigation"
require "./references"
require "./completion"
require "./semantic_tokens"
require "./macro_expand"
require "./diagnostics"
require "./code_actions"

module Opal::IDE
  # Result of a document lifecycle mutation (`open`, `change`, `close`,
  # `disk_changed`) so hosts (LSP warm-up/cancellation, WASM, probes) can react
  # without duplicating index routing or invalidation logic.
  record UpdateResult,
    state : FileState?,
    file_id : FileId,
    decls_changed : Bool,
    def_changes : Semantics::DefMapBuilder::DefChanges?,
    reason : Workspace::Index::UpdateReason,
    detail : String?,
    removed : Bool = false,
    reverted : Bool = false,
    reused_on_open : Bool = false,
    affected_diagnostics : Array(FileId) = [] of FileId

  # Protocol-free document highlight entry (byte range + read/write flag).
  record HighlightInfo, range : TextRange, write : Bool

  # Protocol-free prepareRename result.
  record PrepareRenameOutcome, range : TextRange?, placeholder : String?, error : String?

  # Protocol-free rename result (`invalid_name` distinguishes invalid
  # identifier syntax from non-renameable targets).
  record RenameOutcome,
    edits : Hash(FileId, Array({TextRange, String}))?,
    error : String?,
    invalid_name : Bool = false

  # Protocol-free type hierarchy entry.
  record TypeHierarchyEntry,
    name : String,
    kind : Semantics::TypeKind,
    site : Semantics::Site,
    declaration_count : Int32,
    view_file : FileId,
    private_file : FileId?

  # Protocol-free incoming call hierarchy group for one caller def (or top-level
  # file when `caller` is nil).
  record IncomingCallGroup,
    caller : CallItem?,
    file : FileState,
    def_map : Semantics::DefMap,
    ranges : Array(TextRange)

  # Protocol-free stateful IDE session owning workspace roots, `VFS`,
  # `BodyCache`, per-view `IDE::Typing` engines, and unified editor query
  # chains over byte offsets and `TextRange`s.
  #
  # Supports both `1..N` multi-root workspaces (`Session.new` + `#add_root` /
  # `#remove_root`) and zero-overhead single-root construction
  # (`Session.new(project)`). Contains no LSP, JSON-RPC, disk-cache, or
  # external compiler dependencies.
  class Session
    getter vfs : VFS
    getter indexes = [] of Workspace::Index
    getter body_cache = BodyCache.new
    getter typing_sources = Typing::SourceCache.new

    # Typing state per DefMap (one per program view): a new map
    # (declarations changed) means a fresh type table and caches.
    @typings = {} of UInt64 => {Semantics::DefMap, Typing}
    # Published answers can outlive the inference LRU. Keep their reads
    # separately, including clean answers that may acquire a new error.
    # After eviction, retain just the shared file closure. Summary identities
    # are engine-local and cannot be compared against a rebuilt program.
    private alias DiagnosticReads = {UInt64, Set(Types::Summaries::Read)?} | Set(FileId)
    @diagnostic_reads = {} of FileId => DiagnosticReads
    @typing_created = 0_i64
    @typing_discarded = 0_i64
    @typing_summaries_discarded = 0_i64
    @typing_selective_invalidations = 0_i64
    @typing_summaries_invalidated = 0_i64

    # Index per fiber: concurrent requests/jobs keep their routed index while
    # yielding.
    @scoped = {} of UInt64 => Workspace::Index
    # Index of the last workspace document queried: answers for files under no
    # root (e.g. a stdlib file opened via go-to-definition).
    @last_index : Workspace::Index? = nil

    def initialize(@vfs : VFS = VFS.new)
    end

    # Single-root convenience constructor for probes, shards, specs, and WASM.
    def self.new(
      project : Workspace::Project,
      vfs : VFS = VFS.new,
      *,
      load : Bool = true,
      workers : Int32? = nil,
      build_def_map : Bool = true,
    ) : self
      session = new(vfs)
      session.add_root(project, load: load, workers: workers, build_def_map: build_def_map)
      session
    end

    # -- multi-root routing ---------------------------------------------------

    def index? : Workspace::Index?
      @scoped[Fiber.current.object_id]? || @indexes.first?
    end

    def index : Workspace::Index
      index? || raise RuntimeError.new("workspace not indexed")
    end

    def primary_index? : Workspace::Index?
      @indexes.first?
    end

    def primary_index : Workspace::Index
      @indexes.first? || raise RuntimeError.new("workspace not indexed")
    end

    # Runs the block with *idx* as `#index` on the current fiber.
    def with_index(idx : Workspace::Index, & : -> T) : T forall T
      fid = Fiber.current.object_id
      prev = @scoped[fid]?
      @scoped[fid] = idx
      begin
        idx.with_view_leases { yield }
      ensure
        prev ? (@scoped[fid] = prev) : @scoped.delete(fid)
      end
    end

    # The index whose root holds *path* (longest root: a nested folder wins
    # over its parent).
    def owner_index(path : String) : Workspace::Index?
      best = nil.as(Workspace::Index?)
      @indexes.each do |i|
        root = i.project.root
        next unless path.starts_with?(root.ends_with?('/') ? root : root + "/")
        best = i if best.nil? || root.size > best.project.root.size
      end
      best
    end

    # The index that answers for *file*: its root's, else the last used one
    # when it has the file, else the first that has it, else the primary one.
    def index_for(file : FileId) : Workspace::Index
      if (path = VFS.path_for(@vfs.uri(file))) && (own = owner_index(path))
        return own
      end
      if (last = @last_index) && last.entry?(file) && @indexes.includes?(last)
        return last
      end
      @indexes.find(&.entry?(file)) || primary_index
    end

    def remember_last_index(file : FileId, idx : Workspace::Index) : Nil
      if VFS.path_for(@vfs.uri(file)).try { |p| owner_index(p) }
        @last_index = idx
      end
    end

    # Indexes to update when *file* changes: its root's and every index that
    # has it (the primary one for a file nobody has yet).
    def indexes_touching(file : FileId) : Array(Workspace::Index)
      return [] of Workspace::Index if @indexes.empty?
      own = VFS.path_for(@vfs.uri(file)).try { |p| owner_index(p) }
      list = @indexes.select { |i| i.same?(own) || i.entry?(file) }
      list << primary_index if list.empty?
      list
    end

    def sort_roots!(root_order : Array(String)) : Nil
      @indexes.sort_by! { |i| root_order.index(i.project.root) || root_order.size }
    end

    # Aliases a symlinked document URI to its canonical path inside an owned
    # root, when applicable.
    def alias_document(uri : String) : Nil
      return if @indexes.empty?
      path = VFS.path_for(@vfs.canonical_uri(uri)) || return
      return if owner_index(path)
      real = File.realpath(path) rescue return
      return if real == path
      target = @vfs.canonical_uri(VFS.uri_for(real))
      @vfs.alias_file(uri, target) if VFS.path_for(target).try { |p| owner_index(p) }
    end

    # -- workspace root lifecycle ---------------------------------------------

    # Adds and optionally indexes a workspace root, sharing already-parsed
    # library `ItemTree`s from existing roots (`Index#seed`).
    #
    # *configure* runs before `Index#load` so native hosts can attach cache
    # adapters, expansion budgets, build-yield checkpoints, or post-build hooks
    # without coupling `Session` to native subsystems.
    def add_root(
      project : Workspace::Project,
      *,
      load : Bool = true,
      workers : Int32? = nil,
      on_file : (Int32 -> Nil)? = nil,
      before_def_map : (Workspace::Index -> Nil)? = nil,
      build_def_map : Bool = true,
      configure : (Workspace::Index -> Nil)? = nil,
    ) : Workspace::Index
      root = project.root
      @vfs.claim(root)
      if (real = (File.realpath(root) rescue nil)) && real != root
        @vfs.alias_dir(real, root)
      end

      i = Workspace::Index.new(project, @vfs)
      i.on_view_evicted = ->(map : Semantics::DefMap, files : Set(FileId)) { release_typing(map, files) }
      configure.try(&.call(i))
      if load
        unless @indexes.empty?
          seed = {} of String => {Int64, Int64, Items::ItemTree}
          @indexes.each { |o| seed.merge!(o.library_trees) }
          i.seed = seed
        end
        workers ? i.load(workers, on_file) : i.load(on_file: on_file)
        i.seed = nil
      end
      @indexes << i
      # Open buffers may have arrived before indexing; they win.
      @vfs.snapshot.files.each { |f| i.update(f) if f.overlay? && indexes_touching(f.id).includes?(i) }
      if build_def_map
        before_def_map.try(&.call(i))
        i.def_map
        i.flush_expansion_cache
      end
      i
    end

    # Drops *root*'s index, prunes dead typings, and re-applies open overlays
    # under *root* to any remaining touching indexes.
    def remove_root(root : String) : Workspace::Index?
      idx = @indexes.find { |i| i.project.root == root } || return nil
      idx.flush_cache
      @indexes.delete(idx)
      @last_index = nil if @last_index.same?(idx)
      prune_dead_typings
      prefix = root.ends_with?('/') ? root : root + "/"
      @vfs.snapshot.files.each do |f|
        next unless f.overlay? && VFS.path_for(f.uri).try(&.starts_with?(prefix))
        indexes_touching(f.id).each(&.update(f))
      end
      idx
    end

    def clear_roots : Nil
      @indexes.clear
      @last_index = nil
      clear_all_typings
    end

    # -- document lifecycle ---------------------------------------------------

    def document(uri : String) : FileState?
      @vfs.file?(uri) || @vfs.load(uri)
    end

    def open(uri : String, text : String, version : Int64 = 1_i64) : UpdateResult
      was_open = @vfs.open?(uri)
      state = @vfs.open(uri, text, version)
      touching = indexes_touching(state.id)
      if !was_open && !touching.empty? && touching.all?(&.unchanged_for_open?(state))
        touching.each(&.record_unchanged_open(state))
        return UpdateResult.new(state, state.id, false, nil, Workspace::Index::UpdateReason::Unchanged, nil, reused_on_open: true)
      end
      apply_index_update(state)
    end

    def change(
      uri : String,
      version : Int64,
      changes : Enumerable({LineCol?, LineCol?, String}),
      encoding : PositionEncoding = PositionEncoding::UTF8,
    ) : UpdateResult
      state = @vfs.change(uri, version, changes, encoding)
      @typing_sources.evict_file(state.id)
      @typings.each_value { |(_, t)| t.evict_file(state.id, keep_revision: state.revision) }
      apply_index_update(state)
    end

    # Full-text replacement convenience overload for protocol-free callers.
    def change(uri : String, text : String, version : Int64? = nil) : UpdateResult
      next_version = version || ((@vfs.file?(uri).try(&.version) || 0_i64) + 1_i64)
      change(uri, next_version, [{nil.as(LineCol?), nil.as(LineCol?), text}], PositionEncoding::UTF8)
    end

    def close(uri : String) : UpdateResult
      closed_text = @vfs.file?(uri).try(&.text)
      @vfs.close(uri, reload: false)
      closed_id = @vfs.id_for(uri)
      @diagnostic_reads.delete(closed_id)
      @body_cache.evict(closed_id)
      @typing_sources.evict_file(closed_id)
      if @indexes.empty?
        return UpdateResult.new(nil, closed_id, false, nil, Workspace::Index::UpdateReason::Unchanged, nil)
      end
      result = UpdateResult.new(nil, closed_id, false, nil, Workspace::Index::UpdateReason::Unchanged, nil)
      path = VFS.path_for(@vfs.uri(closed_id))
      if path && File.file?(path)
        disk_text = begin
          File.read(path)
        rescue File::Error | IO::Error
          nil
        end
        if closed_text && disk_text && disk_text == closed_text
          keep_rev = @vfs.current_revision_of(closed_id)
          @typings.each_value { |(_, t)| t.evict_file(closed_id, keep_revision: keep_rev == 0_u64 ? nil : keep_rev) }
        elsif state = @vfs.read_transient(uri)
          begin
            @typings.each_value { |(_, t)| t.evict_file(closed_id, keep_revision: state.revision) }
            result = apply_index_update(state).copy_with(state: nil, reverted: true)
          ensure
            state.tree.dispose
          end
        else
          @typings.each_value { |(_, t)| t.evict_file(closed_id) }
        end
      else
        @typings.each_value { |(_, t)| t.evict_file(closed_id) }
        @indexes.each(&.remove(closed_id))
        result = UpdateResult.new(nil, closed_id, true, nil, Workspace::Index::UpdateReason::InvalidateFileRemoved, nil, removed: true)
      end
      @indexes.each(&.evict_idle_views)
      prune_dead_typings
      result
    end

    def disk_changed(uri : String, *, deleted : Bool = false) : UpdateResult
      watched_id = @vfs.id_for(uri)
      @vfs.disk_changed(uri)
      @typing_sources.evict_file(watched_id)
      @typings.each_value { |(_, t)| t.evict_file(watched_id) } unless @vfs.open?(uri)
      if @indexes.empty? || @vfs.open?(uri)
        return UpdateResult.new(nil, watched_id, false, nil, Workspace::Index::UpdateReason::Unchanged, nil)
      end
      if deleted
        @indexes.each(&.remove(watched_id))
        prune_dead_typings
        return UpdateResult.new(nil, watched_id, true, nil, Workspace::Index::UpdateReason::InvalidateFileRemoved, nil, removed: true)
      end
      if state = @vfs.load(uri)
        return apply_index_update(state)
      end
      UpdateResult.new(nil, watched_id, false, nil, Workspace::Index::UpdateReason::Unchanged, nil)
    end

    # -- shared resource & typing accessors -----------------------------------

    def bodies(state : FileState) : Bodies
      @body_cache.for(state)
    end

    def evict_bodies(id : FileId) : Nil
      @body_cache.evict(id)
    end

    def locals(state : FileState) : Locals
      Locals.new(state, bodies(state))
    end

    def analysis(state : FileState, idx : Workspace::Index = index_for_query(state.id)) : Analysis
      Analysis.new(state, idx, idx.def_map_for(state.id))
    end

    def typing(file : FileId, idx : Workspace::Index = index_for_query(file)) : Typing
      map = idx.def_map_for(file)
      key = map.object_id
      if (t = @typings[key]?) && t[0].same?(map)
        return t[1]
      end
      prune_dead_typings
      @typing_created += 1
      @typings[key] = {map, Typing.new(map, @vfs, idx.project.crystal_version, sources: @typing_sources)}
      @typings[key][1]
    end

    def typing(state : FileState, idx : Workspace::Index = index_for_query(state.id)) : Typing
      typing(state.id, idx)
    end

    # Existing live `IDE::Typing` for *file* without building a new DefMap.
    def existing_typing(file : FileId, idx : Workspace::Index = index_for_query(file)) : Typing?
      map = idx.built_def_map_for?(file) || return nil
      if (t = @typings[map.object_id]?) && t[0].same?(map)
        t[1]
      end
    end

    def type_info(state : FileState, *, aliases : Bool = true, idx : Workspace::Index = index_for_query(state.id)) : TypeInfo
      TypeInfo.new(state, bodies(state), typing(state, idx)).tap do |t|
        t.aliases = aliases
        t.stdlib_dir = idx.project.stdlib_dir
      end
    end

    # Token and declaration requests can evict a map without ever asking
    # for another typing. Release its engine at the eviction boundary.
    private def release_typing(map : Semantics::DefMap, files : Set(FileId)) : Nil
      pair = @typings.delete(map.object_id) || return
      engine = pair[1]
      @typing_discarded += 1
      @typing_summaries_discarded += engine.summaries.size
      @diagnostic_reads.each do |reader, source|
        next if source.is_a?(Set)
        @diagnostic_reads[reader] = files if source[0] == engine.object_id
      end
    end

    def prune_dead_typings : Nil
      @typings.reject! do |_, (m, t)|
        dead = @indexes.none?(&.live_map?(m))
        if dead
          @typing_discarded += 1
          @typing_summaries_discarded += t.summaries.size
        end
        dead
      end
    end

    def clear_all_typings : Nil
      @typings.each_value do |(_, t)|
        @typing_discarded += 1
        @typing_summaries_discarded += t.summaries.size
      end
      @typings.clear
    end

    # -- syntax-tier queries (DefMap-free) ------------------------------------

    def folding_ranges(state : FileState) : Array(FoldInfo)
      SyntaxFeatures.new(state).folding_ranges
    end

    def selection_ranges(state : FileState, offset : UInt32) : Array(TextRange)
      SyntaxFeatures.new(state).selection_ranges(offset)
    end

    def block_form_refactor(state : FileState, offset : UInt32) : BlockForm::Edit | String | Nil
      BlockForm.convert(state, offset)
    end

    def syntax_tree(uri : String) : String?
      document(uri).try(&.tree.root.sexp)
    end

    # -- declaration-tier queries ---------------------------------------------

    def document_symbols(state : FileState) : Array(SymbolInfo)
      analysis(state).document_symbols
    end

    @symbol_search = Analysis::SymbolSearch.new

    def workspace_symbols(query : String) : Array(WorkspaceSymbolInfo)
      @symbol_search.search(@indexes, query)
    end

    def document_links(state : FileState) : Array(LinkInfo)
      analysis(state).document_links
    end

    def prepare_type_hierarchy(
      state : FileState,
      offset : UInt32,
      *,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : TypeHierarchyEntry?
      idx = index_for_query(state.id)
      target = references_finder(idx, max_candidates: max_candidates, on_progress: on_progress)
        .target_at(References::Context.new(state, bodies(state), typing(state, idx)), offset)
      return nil unless target.is_a?(PathTarget) && target.type?
      map = idx.def_map_for(state.id)
      priv_file = target.sites.first?.try { |s| map.file_private_owner(map.namespace_at(s.file, s.item.name_range.start)) }
      id = if priv_file
             map.lookup_path(target.full_name, Semantics::DefMap::PROGRAM, file: priv_file, include_private: true)
           else
             map.lookup_path("::" + target.full_name, include_private: true)
           end || return nil
      type_hierarchy_entry(map, id, state.id)
    end

    def type_hierarchy_supertypes(file : FileId, full_name : String, private_file : FileId? = nil) : Array(TypeHierarchyEntry)
      type_hierarchy(file, full_name, private_file, super: true)
    end

    def type_hierarchy_subtypes(file : FileId, full_name : String, private_file : FileId? = nil) : Array(TypeHierarchyEntry)
      type_hierarchy(file, full_name, private_file, super: false)
    end

    # -- typed / semantic-tier queries ----------------------------------------

    def definition(state : FileState, offset : UInt32) : Array(Location)
      idx = index_for_query(state.id)
      a = analysis(state, idx)
      paths = a.require_definitions(offset)
      unless paths.empty?
        return paths.map { |path| Location.new(@vfs.id_for(VFS.uri_for(path)), TextRange.empty(0_u32)) }
      end
      if r = locals(state).definition(offset)
        return [Location.new(state.id, r)]
      end
      ti = type_info(state, idx: idx)
      ivars = ti.ivar_definitions(offset)
      unless ivars.empty?
        return ivars.map { |s| Location.new(s.file, s.item.name_range) }
      end
      sites = ti.method_definitions(offset)
      unless sites.empty?
        return sites.map { |s| Location.new(s.file, s.item.name_range) }
      end
      a.definition(offset)
    end

    def hover(state : FileState, offset : UInt32, *, aliases : Bool = true) : HoverInfo?
      idx = index_for_query(state.id)
      ti = type_info(state, aliases: aliases, idx: idx)
      a = analysis(state, idx)
      # A constant first: an enum member's name also carries its macro-made
      # predicate (`red?`), and a constant is never a method or accessor name.
      if hit = ti.const_hover(offset, a)
        return HoverInfo.new(hit[0], hit[1])
      end
      # The name in `property name = "x"` lowers to a class-body local:
      # the accessor wins.
      if hit = ti.accessor_macro_hover(offset)
        return HoverInfo.new(hit[0], hit[1])
      end
      if hit = ti.local_hover(offset)
        return HoverInfo.new(hit[0], hit[1])
      end
      if hit = ti.var_hover(offset) || ti.self_hover(offset) || ti.def_hover(offset) || ti.c_decl_hover(offset) ||
               ti.decl_param_hover(offset) || ti.literal_hover(offset) || ti.key_or_op_hover(offset) || ti.method_hover(offset)
        return HoverInfo.new(hit[0], hit[1])
      end
      a.hover(offset)
    end

    def document_highlights(state : FileState, offset : UInt32) : Array(HighlightInfo)
      idx = index_for_query(state.id)
      if tp = analysis(state, idx).type_param_at(offset)
        return TypeParams.uses(state, tp, idx.def_map_for(state.id)).map { |r| HighlightInfo.new(r, false) }
      end
      locals(state).highlights(offset).map { |r| HighlightInfo.new(r.range, !r.kind.read?) }
    end

    def references(
      state : FileState,
      offset : UInt32,
      *,
      include_declaration : Bool = true,
      include_possible : Bool = false,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : Array(Reference)
      idx = index_for_query(state.id)
      local = def_name_at?(state, offset, idx, max_candidates: max_candidates, on_progress: on_progress) ? [] of HIR::Reference : locals(state).references(offset, include_declaration)
      unless local.empty?
        return local.map { |r| Reference.new(state.id, r.range, exact: true, declaration: r.kind.decl?) }
      end
      finder = references_finder(idx, max_candidates: max_candidates, on_progress: on_progress)
      ctx = References::Context.new(state, bodies(state), typing(state, idx))
      target = finder.target_at(ctx, offset) || return [] of Reference
      on_progress.try(&.call("", state.id))
      refs = finder.find(target, state.id)
      refs.select do |r|
        (!r.declaration || include_declaration) && (r.exact || include_possible)
      end
    end

    def prepare_rename(
      state : FileState,
      offset : UInt32,
      *,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : PrepareRenameOutcome
      idx = index_for_query(state.id)
      if !def_name_at?(state, offset, idx, max_candidates: max_candidates, on_progress: on_progress) && (hit = locals(state).prepare_rename(offset))
        return PrepareRenameOutcome.new(hit[0], hit[1], nil)
      end
      plan = rename_plan(state, offset, nil, idx, search: false, max_candidates: max_candidates, on_progress: on_progress)
      if err = plan.error
        return PrepareRenameOutcome.new(nil, nil, err)
      end
      r = plan.range || return PrepareRenameOutcome.new(nil, nil, "nothing to rename here")
      PrepareRenameOutcome.new(r, state.text.byte_slice(r.start, r.size), nil)
    end

    def rename(
      state : FileState,
      offset : UInt32,
      new_name : String,
      *,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : RenameOutcome
      idx = index_for_query(state.id)
      if !def_name_at?(state, offset, idx, max_candidates: max_candidates, on_progress: on_progress) && locals(state).prepare_rename(offset)
        unless Locals.valid_local?(new_name)
          return RenameOutcome.new(nil, "#{new_name.inspect} is not a valid local variable name", invalid_name: true)
        end
        edits = locals(state).rename(offset, new_name) ||
                return RenameOutcome.new(nil, "cannot rename this symbol")
        return RenameOutcome.new({state.id => edits}, nil)
      end
      plan = rename_plan(state, offset, new_name, idx, search: true, max_candidates: max_candidates, on_progress: on_progress)
      if err = plan.error
        return RenameOutcome.new(nil, err)
      end
      changes = {} of FileId => Array({TextRange, String})
      plan.edits.not_nil!.each do |r|
        (changes[r.file] ||= [] of {TextRange, String}) << {r.range, new_name}
      end
      RenameOutcome.new(changes, nil)
    end

    def semantic_tokens(state : FileState, range : TextRange? = nil) : Array(Token)
      idx = index_for_query(state.id)
      stdlib = idx.project.stdlib_dir
      is_std = ->(f : FileId) { !!stdlib && (VFS.path_for(@vfs.uri(f)) || "").starts_with?(stdlib.not_nil!) }
      SemanticTokens.new(state, bodies(state), idx.def_map_for(state.id), is_std).tokens(range)
    end

    def expand_macro(state : FileState, offset : UInt32) : ExpandMacroResult
      idx = index_for_query(state.id)
      MacroExpand.new(state, idx, bodies(state), typing(state, idx), @vfs).expand(offset)
    end

    def completion(
      state : FileState,
      offset : UInt32,
      options : CompletionOptions = CompletionOptions.new,
      trigger : String? = nil,
    ) : Array(CompletionItem)
      idx = index_for_query(state.id)
      Completion.new(state, idx, typing(state, idx), options).complete(offset, trigger)
    end

    def implementation(state : FileState, offset : UInt32) : Array(Location)
      idx = index_for_query(state.id)
      navigation(state, idx).implementations(offset).map { |s| Location.new(s.file, s.item.name_range) }
    end

    def type_definition(state : FileState, offset : UInt32) : Array(Location)
      idx = index_for_query(state.id)
      navigation(state, idx).type_definitions(offset, ->(f : FileId) { idx.library_file?(f) })
        .map { |s| Location.new(s.file, s.item.name_range) }
    end

    def signature_help(state : FileState, offset : UInt32) : SignatureHelpResult?
      idx = index_for_query(state.id)
      SignatureHelp.new(state, typing(state, idx)).help(offset)
    end

    def inlay_hints(state : FileState, range : TextRange, kinds : InlayHintKinds = InlayHintKinds.new) : Array(InlayHint)
      idx = index_for_query(state.id)
      type_info(state, aliases: kinds.aliases, idx: idx).inlay_hints(range, kinds)
    end

    def prepare_call_hierarchy(state : FileState, offset : UInt32) : {Array(CallItem), Semantics::DefMap}?
      idx = index_for_query(state.id)
      nav = navigation(state, idx)
      item = nav.call_item_at(offset)
      map = idx.def_map_for(state.id)
      if item.nil? && (hit = type_info(state, idx: idx).call_at(offset))
        _, matches, _ = hit
        items = matches.first(10).map { |m| CallItem.new(m.site, m.owner) }
        return {items, map}
      end
      item ? {[item], map} : nil
    end

    def outgoing_calls(state : FileState, start_offset : UInt32) : {Array(OutgoingCall), Semantics::DefMap}
      idx = index_for_query(state.id)
      nav = navigation(state, idx)
      map = idx.def_map_for(state.id)
      item = nav.call_item_at(start_offset + 1) || return {[] of OutgoingCall, map}
      {nav.outgoing_calls(item), map}
    end

    def incoming_calls(
      state : FileState,
      start_offset : UInt32,
      *,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : Array(IncomingCallGroup)
      idx = index_for_query(state.id)
      item = navigation(state, idx).call_item_at(start_offset + 1) || return [] of IncomingCallGroup
      finder = references_finder(idx, max_candidates: max_candidates, on_progress: on_progress)
      target = MethodTarget.new(item.site.item.name, [item.site], item.owner)
      groups = {} of {FileId, UInt32} => {CallItem?, FileState, Array(TextRange)}
      on_progress.try(&.call("", state.id))
      refs = finder.find(target, state.id)
      refs.each do |r|
        next if r.declaration || !r.exact
        st = @vfs.file?(@vfs.uri(r.file)) || @vfs.load(@vfs.uri(r.file)) || next
        caller = navigation(st, idx).call_item_at(r.range.start)
        key = {r.file, caller.try(&.site.item.range.start) || 0_u32}
        g = groups[key] ||= {caller, st, [] of TextRange}
        g[2] << r.range
      end
      groups.values.map do |(caller, st, ranges)|
        IncomingCallGroup.new(caller, st, idx.def_map_for(st.id), ranges)
      end
    end

    # -- observability --------------------------------------------------------

    def typing_churn_stats
      {
        created:                 @typing_created,
        discarded:               @typing_discarded,
        summaries_discarded:     @typing_summaries_discarded,
        selective_invalidations: @typing_selective_invalidations,
        summaries_invalidated:   @typing_summaries_invalidated,
      }
    end

    def reset_typing_perf_telemetry : Nil
      @typing_created = 0_i64
      @typing_discarded = 0_i64
      @typing_summaries_discarded = 0_i64
      @typing_selective_invalidations = 0_i64
      @typing_summaries_invalidated = 0_i64
    end

    def memory_stats
      typing_entries = @typings.values.map { |(_, t)| t.memory_stats }
      {
        vfs:            @vfs.memory_stats,
        body_cache:     @body_cache.memory_stats,
        typing_sources: @typing_sources.memory_stats,
        indexes:        @indexes.map(&.memory_stats),
        typings:        {
          count:   typing_entries.size,
          entries: typing_entries,
          churn:   typing_churn_stats,
        },
      }
    end

    # -- internal helpers -----------------------------------------------------

    private def index_for_query(file : FileId) : Workspace::Index
      if scoped = @scoped[Fiber.current.object_id]?
        return scoped
      end
      idx = index_for(file)
      remember_last_index(file, idx)
      idx
    end

    private def apply_index_update(state : FileState) : UpdateResult
      decls_changed = false
      merged_removed = [] of UInt64
      merged_names = Set(String).new
      reason = Workspace::Index::UpdateReason::Unchanged
      detail = nil.as(String?)
      indexes_touching(state.id).each do |idx|
        changed, def_changes = idx.update_with_changes(state)
        if changed && !decls_changed
          reason = idx.last_update_reason
          detail = idx.last_update_detail
        elsif !decls_changed && !changed && reason.unchanged?
          reason = idx.last_update_reason
          detail = idx.last_update_detail
        end
        decls_changed ||= changed
        if dc = def_changes
          merged_removed.concat(dc.removed_items)
          dc.changed_names.each { |n| merged_names << n }
        end
      end
      changes = if merged_removed.empty? && merged_names.empty?
                  nil
                else
                  Semantics::DefMapBuilder::DefChanges.new(merged_removed, merged_names)
                end
      prune_dead_typings if decls_changed
      affected = [] of FileId
      @diagnostic_reads.each do |reader, source|
        affected << reader if reader != state.id && source.is_a?(Set) && source.includes?(state.id)
      end
      @typings.each_value do |(m, t)|
        next unless @indexes.any?(&.map_contains_file?(m, state.id))
        @typing_selective_invalidations += 1
        dropped = t.invalidate_summary_reads(
          state.id,
          removed_items: changes.try(&.removed_items),
          changed_names: changes.try(&.changed_names),
        )
        @typing_summaries_invalidated += dropped.size
        @diagnostic_reads.each do |reader, source|
          next if source.is_a?(Set)
          engine, reads = source
          next if reader == state.id || engine != t.object_id
          affected << reader if !reads || reads.intersects?(dropped)
        end
      end
      UpdateResult.new(state, state.id, decls_changed, changes, reason, detail, affected_diagnostics: affected)
    end

    private def navigation(state : FileState, idx : Workspace::Index) : Navigation
      Navigation.new(state, bodies(state), typing(state, idx), analysis(state, idx))
    end

    private def references_finder(
      idx : Workspace::Index,
      *,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : References
      root = idx.project.root
      progress_cb = on_progress || ->(_progress : String, _file : FileId?) { nil }
      References.new(idx, ->(file : FileId) do
        uri = @vfs.uri(file)
        st = @vfs.file?(uri) || @vfs.load(uri)
        st.try { |x| References::Context.new(x, bodies(x), typing(x, idx)) }
      end, ->(r : Reference) do
        path = VFS.path_for(@vfs.uri(r.file)) || @vfs.uri(r.file)
        line = @vfs.line_index_for(r.file).try { |li| li.position(r.range.start, PositionEncoding::UTF8).line + 1 }
        "#{Path[path].relative_to(root)}:#{line}"
      end, progress_cb, ->(file : FileId) { existing_typing(file, idx) }).tap do |f|
        f.max_candidates = max_candidates
      end
    end

    private def def_name_at?(
      state : FileState,
      offset : UInt32,
      idx : Workspace::Index,
      *,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : Bool
      references_finder(idx, max_candidates: max_candidates, on_progress: on_progress)
        .def_name_at?(References::Context.new(state, bodies(state), typing(state, idx)), offset)
    end

    private def rename_plan(
      state : FileState,
      offset : UInt32,
      new_name : String?,
      idx : Workspace::Index,
      *,
      search : Bool = true,
      max_candidates : Int32 = 2000,
      on_progress : Proc(String, FileId?, Nil)? = nil,
    ) : References::RenamePlan
      ctx = References::Context.new(state, bodies(state), typing(state, idx))
      on_progress.try(&.call("", state.id))
      references_finder(idx, max_candidates: max_candidates, on_progress: on_progress)
        .rename_plan(ctx, offset, new_name, search)
    end

    def diagnostics(
      state : FileState,
      *,
      options : DiagnosticsOptions = DiagnosticsOptions.new,
    ) : DiagnosticsResult
      diagnostic_scan(state, options: options).run
    end

    def diagnostic_scan(state : FileState, *, options : DiagnosticsOptions, semantic_only : Bool = false) : Diagnostics
      idx = index_for_query(state.id)
      # Only instantiate/fetch Bodies and Typing when call/type checks are enabled.
      if options.enabled && options.max_tier >= 4
        # A diagnostic scan visits every method. Keep its HIR transient as
        # in workspace warm-up, while sharing the view's inference results.
        engine = typing(state, idx)
        if state.overlay?
          # A dependency may change between slices before we know the full
          # read set. Invalidate conservatively until the scan commits.
          file = state.id
          identity = engine.object_id
          @diagnostic_reads[file] = {identity, nil}
          reads = Set(Types::Summaries::Read).new
          commit = ->(complete : Bool) {
            # A suspended scan can finish after its map was evicted.
            source = @diagnostic_reads[file]?
            if source.is_a?(Tuple) && source[0] == identity
              @diagnostic_reads[file] = {identity, complete ? reads : nil}
            end
            nil
          }
        end
        Diagnostics.new(state, idx, options, typing: engine, reads: reads, semantic_only: semantic_only, on_complete: commit)
      else
        Diagnostics.new(state, idx, options, semantic_only: semantic_only)
      end
    end

    def quick_fixes(state : FileState, message : String, diag_range : TextRange) : Array(QuickFixAction)
      idx = index_for_query(state.id)
      CodeActions.quick_fixes_for(state, idx, message, diag_range)
    end

    private def type_hierarchy(
      file : FileId,
      full_name : String,
      private_file : FileId?,
      *,
      super is_super : Bool,
    ) : Array(TypeHierarchyEntry)
      idx = index_for_query(file)
      map = idx.def_map_for(file)
      id = if pf = private_file
             map.lookup_path(full_name, Semantics::DefMap::PROGRAM, file: pf, include_private: true)
           else
             map.lookup_path("::" + full_name, include_private: true)
           end || return [] of TypeHierarchyEntry
      related = if is_super
                  (map.includes(id) + [map.superclass(id)].compact).uniq
                else
                  map.subtypes(id)
                end
      related.compact_map { |t| type_hierarchy_entry(map, t, file) }
    end

    private def type_hierarchy_entry(map : Semantics::DefMap, id : Semantics::TypeId, view_file : FileId) : TypeHierarchyEntry?
      info = map[id]
      sites = info.declaration_sites
      site = sites.first? || return nil
      TypeHierarchyEntry.new(
        name: info.full_name,
        kind: info.kind,
        site: site,
        declaration_count: sites.size,
        view_file: view_file,
        private_file: map.file_private_owner(id),
      )
    end
  end
end
