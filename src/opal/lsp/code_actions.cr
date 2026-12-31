require "./features"
require "../ide/block_form"

module Opal::LSP
  # `textDocument/codeAction`: quick fixes for compiler diagnostics, and
  # `refactor.rewrite` actions at the cursor (block form).
  #
  # Works from the diagnostics the client sends back (`context.diagnostics`,
  # published by `diagnostics.cr`), so every action answers an actual
  # compiler error:
  #
  # - "Did you mean 'x'?" in the message: replace the diagnostic's range
  #   with the compiler's suggestion.
  # - `undefined constant Foo` where a workspace file of the same program
  #   declares `Foo` at the top level: add `require "./relative/path"`
  #   after the file's last top-level require (or at the top).
  class Server
    private def code_action(params : JSON::Any) : Array(CodeAction)
      state = document(params)
      diags = params.dig?("context", "diagnostics").try(&.as_a?) || [] of JSON::Any
      actions = [] of CodeAction
      only = params.dig?("context", "only").try(&.as_a?).try &.map(&.as_s)
      if only.nil? || only.any? { |k| "refactor.rewrite".starts_with?(k) }
        start = offset(state, params["range"]["start"])
        case r = @session.block_form_refactor(state, start)
        when IDE::BlockForm::Edit
          edit = WorkspaceEdit.new({vfs.client_uri(state.id) => [TextEdit.new(range_json(state, r.range), r.text)]})
          actions << CodeAction.new(r.title, "refactor.rewrite", edit: edit)
        when String
          actions << CodeAction.new("Convert block form", "refactor.rewrite", disabled: CodeActionDisabled.new(r))
        end
      end
      return actions if only && only.none? { |k| "quickfix".starts_with?(k) }
      client_uri = vfs.client_uri(state.id)
      diags.each do |d|
        source = d["source"]?.try(&.as_s?)
        next unless source == "crystal" || source == "opal"
        message = d["message"]?.try(&.as_s?) || next
        diag_range = parse_text_range(state, d["range"])
        @session.quick_fixes(state, message, diag_range).each do |fix|
          actions << quick_fix(fix.title, d, client_uri, range_json(state, fix.range), fix.replacement, preferred: fix.preferred)
        end
      end
      actions
    end

    private def quick_fix(title : String, diag : JSON::Any, uri : String, range : Range, text : String, preferred = false) : CodeAction
      edit = WorkspaceEdit.new({uri => [TextEdit.new(range, text)]})
      CodeAction.new(title, "quickfix", diagnostics: [diag], is_preferred: preferred, edit: edit)
    end

    private def parse_text_range(state : FileState, json : JSON::Any) : TextRange
      s = json["start"]
      e = json["end"]
      start = state.line_index.offset(LineCol.new(s["line"].as_i64.to_u32, s["character"].as_i64.to_u32), @encoding)
      stop = state.line_index.offset(LineCol.new(e["line"].as_i64.to_u32, e["character"].as_i64.to_u32), @encoding)
      TextRange.new(start, Math.max(start, stop))
    end
  end
end
