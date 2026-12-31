require "../workspace/index"

module Opal::IDE
  # Protocol-free quick-fix action with a byte-range text replacement.
  record QuickFixAction,
    title : String,
    range : TextRange,
    replacement : String,
    preferred : Bool = false

  # Protocol-free quick fixes driven by diagnostic messages (works identically
  # for both live native `"opal"` diagnostics and `"crystal"` compiler
  # diagnostics, shared by native LSP and WASM).
  module CodeActions
    # Generates quick fixes for a diagnostic covering *diag_range* with *message*.
    def self.quick_fixes_for(
      state : FileState,
      index : Workspace::Index,
      message : String,
      diag_range : TextRange,
    ) : Array(QuickFixAction)
      actions = [] of QuickFixAction
      if m = message.match(/Did you mean '([^']+)'\?/)
        actions << QuickFixAction.new("Replace with '#{m[1]}'", diag_range, m[1], preferred: true)
      end
      if m = message.match(/\Aundefined constant ([A-Z][\w:]*)/)
        actions.concat(require_actions(state, index, m[1]))
      end
      actions
    end

    # `require` edits for workspace files whose top-level declarations include
    # *name* (first path segment). Files already required, the file itself,
    # and library files are skipped.
    def self.require_actions(
      state : FileState,
      index : Workspace::Index,
      name : String,
    ) : Array(QuickFixAction)
      head = name.split("::").first
      path = VFS.path_for(state.uri) || return [] of QuickFixAction
      dir = File.dirname(path)
      required = index.entry?(state.id).try(&.requires) || [] of String
      insert_range = require_insert_range(state)
      found = [] of QuickFixAction
      index.files_with_word(head).each do |file|
        next if file == state.id || index.library_file?(file)
        entry = index.entry?(file) || next
        next if required.includes?(entry.path)
        next unless entry.items.items.any? do |i|
                      (i.kind.namespace? || i.kind.alias? || i.kind.constant?) &&
                      !i.visibility.private? &&
                      (i.header.try(&.path.first?) || i.name) == head
                    end
        rel = Path[entry.path].relative_to(dir).to_s.rchop(".cr")
        rel = "./#{rel}" unless rel.starts_with?('.')
        found << QuickFixAction.new(%(Add require "#{rel}"), insert_range, %(require "#{rel}"\n))
      end
      found.sort_by(&.title).first(5)
    end

    # Empty byte range at the start of the line after the last top-level
    # `require`, or offset 0 when the file has no top-level `require`.
    def self.require_insert_range(state : FileState) : TextRange
      offset = 0_u32
      text = state.text
      bytesize = text.bytesize.to_u32
      state.tree.root.named_children.each do |n|
        next unless n.kind.require?
        line = state.line_index.line_of(n.end_byte)
        line_end = state.line_index.line_range(line).end
        offset = line_end < bytesize && text.byte_at(line_end.to_i) == '\n'.ord ? line_end + 1_u32 : line_end
      end
      TextRange.empty(offset)
    end
  end
end
