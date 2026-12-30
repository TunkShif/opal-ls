require "../items"
require "../semantics/def_map_builder"

module Opal::Workspace
  # Optional persistent cache hook attached to `Workspace::Index` by a native
  # host (e.g. `src/opal/cache/`). Core `Workspace::Index` runs identically
  # with `cache_adapter = nil` so `core.cr` and `ide.cr` stay free of disk
  # cache dependencies.
  abstract class CacheAdapter
    # Opaque adapter-owned commit token passed from worker threads (`#load_file`
    # / `#on_seed_hit`) back to `#commit` on the indexing fiber.
    abstract class CommitToken
    end

    alias StoreMemoryStats = NamedTuple(
      packs_count: Int32,
      packs_bytes: Int64,
      expansion_packs_count: Int32,
      expansion_packs_entries: Int32,
      expansion_packs_bytes: Int64,
    )

    alias LocalMemoryStats = NamedTuple(
      items_pack_bytes: Int64,
      dirs_pack_bytes: Int64,
      fresh_entries: Int32,
      listed_dirs: Int32,
    )

    # Attempts to load *path* from persistent storage, falling back to
    # *parse_and_lower* / *words_of* on cache miss. Runs on parallel index
    # workers and must be safe for concurrent read-only access.
    #
    # Returns `{items, words, did_parse, commit_token}`.
    abstract def load_file(
      path : String,
      is_library : Bool,
      parse_and_lower : String -> Items::ItemTree,
      words_of : String -> Set(UInt64),
    ) : {Items::ItemTree, Set(UInt64)?, Bool, CommitToken?}

    # Invoked on a worker when a library file matches an in-memory `Index#seed`
    # entry. May return a commit token to record non-global path dependencies.
    def on_seed_hit(path : String, size : Int64, mtime : Int64, items : Items::ItemTree) : CommitToken?
      nil.as(CommitToken?)
    end

    # Invoked on the indexing fiber for each loaded file that returned a token.
    def commit(token : CommitToken, items : Items::ItemTree, words : Set(UInt64)?) : Nil
    end

    # Persists queued item/local cache entries (after `#load` and at shutdown).
    def flush : Nil
    end

    # Persists queued depth-0 macro expansion packs (after initial `#def_map`).
    def flush_expansions : Nil
    end

    # Optional persisted depth-0 expansion lookup for `DefMapBuilder`.
    def lookup_expansion(
      key : Semantics::ExpansionCache::Key,
      validator : Array(Semantics::HostRead) -> Bool,
      file_path : FileId -> String?,
      id_for_path : String -> FileId,
    ) : Semantics::ExpansionCache::Entry?
      nil.as(Semantics::ExpansionCache::Entry?)
    end

    # Optional persisted depth-0 expansion recording for `DefMapBuilder`.
    def record_expansion(
      key : Semantics::ExpansionCache::Key,
      entry : Semantics::ExpansionCache::Entry,
      file_path : FileId -> String?,
    ) : Nil
    end

    def store_memory_stats : StoreMemoryStats?
      nil.as(StoreMemoryStats?)
    end

    def local_memory_stats : LocalMemoryStats?
      nil.as(LocalMemoryStats?)
    end
  end
end
