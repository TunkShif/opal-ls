require "./store"
require "./local"
require "../workspace/index"

module Opal::Cache
  # Persistent disk cache adapter wiring `Cache::Store` (global stdlib/shard
  # packs + depth-0 expansion packs) and `Cache::Local` (project-local packs)
  # onto `Workspace::Index` through `Workspace::CacheAdapter`.
  class IndexAdapter < Workspace::CacheAdapter
    enum TokenKind
      GlobalMiss
      LocalHit
      LocalMiss
    end

    class Token < CommitToken
      getter kind : TokenKind
      getter path : String
      getter meta : FileMeta?

      def initialize(@kind : TokenKind, @path : String, @meta : FileMeta? = nil)
      end
    end

    property store : Store? = nil
    property local : Local? = nil

    def initialize(@store : Store? = nil, @local : Local? = nil)
    end

    def on_seed_hit(path : String, size : Int64, mtime : Int64, items : Items::ItemTree) : CommitToken?
      # Not in the global layer (a path dependency): this root's
      # local cache still records it.
      if @local && !@store.try(&.global?(path))
        Token.new(TokenKind::LocalMiss, path, FileMeta.new(path, size, mtime, 0_u64))
      end
    end

    def load_file(
      path : String,
      is_library : Bool,
      parse_and_lower : String -> Items::ItemTree,
      words_of : String -> Set(UInt64),
    ) : {Items::ItemTree, Set(UInt64)?, Bool, CommitToken?}
      store = @store
      if store && store.global?(path)
        # Global entries are shared between checkouts: unchanged by size
        # and mtime (no read), else validated by content. Stat before
        # reading: a write in between makes the next lookup miss.
        info = File.info(path)
        mtime = Local.mtime(info)
        if is_library && (tree = store.lookup_unchanged(path, info.size, mtime))
          return {tree, nil, false, nil}
        end
        text = File.read(path)
        words = is_library ? nil : words_of.call(text)
        hash = StableHash.hash(text)
        if tree = store.lookup(path, text.bytesize.to_i64, hash)
          return {tree, words, false, nil}
        end
        meta = FileMeta.new(path, text.bytesize.to_i64, mtime, hash)
        return {parse_and_lower.call(text), words, true, Token.new(TokenKind::GlobalMiss, path, meta)}
      end

      if local = @local
        # Local entries: size + mtime, so a hit doesn't read the file.
        # Stat before reading: a write in between makes the next lookup miss.
        info = File.info(path)
        if hit = local.lookup(path, info)
          return {hit.tree, hit.words, false, Token.new(TokenKind::LocalHit, path)}
        end
        text = File.read(path)
        words = is_library ? nil : words_of.call(text)
        meta = FileMeta.new(path, info.size, Local.mtime(info), 0_u64)
        return {parse_and_lower.call(text), words, true, Token.new(TokenKind::LocalMiss, path, meta)}
      end

      text = File.read(path)
      words = is_library ? nil : words_of.call(text)
      {parse_and_lower.call(text), words, true, nil}
    end

    def commit(token : CommitToken, items : Items::ItemTree, words : Set(UInt64)?) : Nil
      return unless token.is_a?(Token)
      case token.kind
      in .global_miss? then @store.try(&.record(token.path, token.meta.not_nil!, items))
      in .local_miss?  then @local.try(&.record(token.path, token.meta.not_nil!, items, words))
      in .local_hit?   then @local.try(&.use(token.path))
      end
    end

    def flush : Nil
      @store.try(&.flush)
      @local.try(&.flush)
    end

    def flush_expansions : Nil
      @store.try(&.flush_expansions)
    end

    def lookup_expansion(
      key : Semantics::ExpansionCache::Key,
      validator : Array(Semantics::HostRead) -> Bool,
      file_path : FileId -> String?,
      id_for_path : String -> FileId,
    ) : Semantics::ExpansionCache::Entry?
      store = @store || return nil
      macro_path = file_path.call(key.macro_file) || return nil
      call_path = file_path.call(key.call_file) || return nil
      found = store.lookup_expansions(
        macro_path,
        key.macro_range,
        key.macro_fingerprint,
        call_path,
        key.call_range,
        key.call_text_hash,
        key.scope_full_name,
        key.owner_kind,
      ) || return nil

      prefix, variants = found
      virtual = Semantics::DefMapBuilder::VIRTUAL_FILE_ID
      variants.each do |variant|
        host_reads = Array(Semantics::HostRead).new(variant.reads.size)
        variant.reads.each do |r|
          case r.kind
          in .flag?
            name = r.text || next
            host_reads << Semantics::FlagRead.new(name, r.flag_value)
          in .version?
            host_reads << Semantics::VersionRead.new(r.text)
          end
        end
        next unless validator.call(host_reads)

        call_file = (cp = variant.span_map.call_path) ? id_for_path.call(prefix + cp) : virtual
        segments = Array(Macros::SpanSegment).new(variant.span_map.segments.size)
        variant.span_map.segments.each do |seg|
          seg_file = (sp = seg.path) ? id_for_path.call(prefix + sp) : virtual
          segments << Macros::SpanSegment.new(
            seg.out_start,
            seg.out_end,
            seg_file,
            seg.src_start,
            seg.src_end,
            seg.kind,
            seg.from_yield,
          )
        end
        span_map = Macros::SpanMap.new(call_file, variant.span_map.call_range, segments)
        return Semantics::ExpansionCache::Entry.new(
          variant.text,
          span_map,
          variant.raw_fingerprint,
          host_reads,
          failed: false,
          skipped_file: variant.skipped_file,
          raw_tree: variant.raw_tree,
        )
      end
      nil
    end

    def record_expansion(
      key : Semantics::ExpansionCache::Key,
      entry : Semantics::ExpansionCache::Entry,
      file_path : FileId -> String?,
    ) : Nil
      store = @store || return
      text = entry.text || return
      span_map = entry.span_map || return
      macro_path = file_path.call(key.macro_file) || return
      call_path = file_path.call(key.call_file) || return

      persisted_reads = Array(PersistedRead).new(entry.reads.size)
      entry.reads.each do |r|
        case r
        when Semantics::FlagRead
          persisted_reads << PersistedRead.flag(r.name, r.value)
        when Semantics::VersionRead
          persisted_reads << PersistedRead.version(r.value)
        else
          return
        end
      end

      virtual = Semantics::DefMapBuilder::VIRTUAL_FILE_ID
      sm_call_path = if span_map.call_file == virtual
                       nil
                     else
                       file_path.call(span_map.call_file) || return
                     end
      segments = Array(PersistedSpanSegment).new(span_map.segments.size)
      span_map.segments.each do |seg|
        seg_path = if seg.file == virtual
                     nil
                   else
                     file_path.call(seg.file) || return
                   end
        segments << PersistedSpanSegment.new(
          seg.out_start,
          seg.out_end,
          seg_path,
          seg.src_start,
          seg.src_end,
          seg.kind,
          seg.from_yield,
        )
      end

      store.record_expansion(
        macro_path: macro_path,
        macro_range: key.macro_range,
        macro_fingerprint: key.macro_fingerprint,
        call_path: call_path,
        call_range: key.call_range,
        call_text_hash: key.call_text_hash,
        scope_full_name: key.scope_full_name,
        owner_kind: key.owner_kind,
        text: text,
        span_map_call_path: sm_call_path,
        span_map_call_range: span_map.call_range,
        span_map_segments: segments,
        raw_fingerprint: entry.raw_fingerprint,
        skipped_file: entry.skipped_file,
        reads: persisted_reads,
        raw_tree: entry.raw_tree,
      )
    end

    def store_memory_stats : StoreMemoryStats?
      @store.try(&.memory_stats)
    end

    def local_memory_stats : LocalMemoryStats?
      @local.try(&.memory_stats)
    end
  end
end

# Native extension preserving `Workspace::Index#store` / `#local` properties
# when the persistent disk cache layer is loaded.
class Opal::Workspace::Index
  def store : Opal::Cache::Store?
    @cache_adapter.as?(Opal::Cache::IndexAdapter).try(&.store)
  end

  def store=(store : Opal::Cache::Store?)
    adapter = ensure_disk_cache_adapter
    adapter.store = store
    @cache_adapter = nil if adapter.store.nil? && adapter.local.nil?
    store
  end

  def local : Opal::Cache::Local?
    @cache_adapter.as?(Opal::Cache::IndexAdapter).try(&.local)
  end

  def local=(local : Opal::Cache::Local?)
    adapter = ensure_disk_cache_adapter
    adapter.local = local
    @cache_adapter = nil if adapter.store.nil? && adapter.local.nil?
    local
  end

  private def ensure_disk_cache_adapter : Opal::Cache::IndexAdapter
    if existing = @cache_adapter.as?(Opal::Cache::IndexAdapter)
      existing
    else
      adapter = Opal::Cache::IndexAdapter.new
      @cache_adapter = adapter
      adapter
    end
  end
end
