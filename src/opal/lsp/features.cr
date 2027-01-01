require "./server"
require "./diagnostics"
require "./formatting"
require "./expand"
require "./warmup"
require "./memory_stats"
require "./perf_stats"

module Opal::LSP
  # Thin LSP protocol shell: capability advertisement, JSON-RPC dispatch,
  # position-encoding conversion, and serialization over `Opal::IDE::Session`.
  class Server
    # LSP SymbolKind values.
    SYMBOL_KINDS = {
      Items::ItemKind::Module      => 2,
      Items::ItemKind::Class       => 5,
      Items::ItemKind::Struct      => 23,
      Items::ItemKind::Enum        => 10,
      Items::ItemKind::Lib         => 3,
      Items::ItemKind::Annotation  => 5,
      Items::ItemKind::Alias       => 26,
      Items::ItemKind::TypeDef     => 26,
      Items::ItemKind::CStruct     => 23,
      Items::ItemKind::CUnion      => 23,
      Items::ItemKind::Constant    => 14,
      Items::ItemKind::Def         => 6,
      Items::ItemKind::Macro       => 12,
      Items::ItemKind::Fun         => 12,
      Items::ItemKind::CVar        => 13,
      Items::ItemKind::CField      => 8,
      Items::ItemKind::InstanceVar => 8,
      Items::ItemKind::ClassVar    => 8,
    }

    private def feature_capabilities
      {
        documentSymbolProvider:          true,
        workspaceSymbolProvider:         true,
        foldingRangeProvider:            true,
        selectionRangeProvider:          true,
        definitionProvider:              true,
        declarationProvider:             true,
        typeDefinitionProvider:          true,
        hoverProvider:                   true,
        documentLinkProvider:            {resolveProvider: false},
        documentHighlightProvider:       true,
        referencesProvider:              true,
        renameProvider:                  {prepareProvider: true},
        completionProvider:              {triggerCharacters: [".", ":", "@", "\"", "/", "["], resolveProvider: false},
        inlayHintProvider:               true,
        implementationProvider:          true,
        documentFormattingProvider:      true,
        documentRangeFormattingProvider: true,
        callHierarchyProvider:           true,
        typeHierarchyProvider:           true,
        codeActionProvider:              {codeActionKinds: ["quickfix", "refactor.rewrite"]},
        signatureHelpProvider:           {triggerCharacters: ["(", ","], retriggerCharacters: [" "]},
        semanticTokensProvider:          {
          legend: {
            tokenTypes:     IDE::TokenType.names.map(&.camelcase(lower: true)),
            tokenModifiers: IDE::TokenModifier.names.reject(&.in?("None", "All")).map(&.camelcase(lower: true)),
          },
          full:  true,
          range: true,
        },
      }
    end

    private def feature_request(method : String, params : JSON::Any)
      case method
      when "textDocument/documentSymbol"       then document_symbol(params)
      when "workspace/symbol"                  then workspace_symbol(params)
      when "textDocument/foldingRange"         then folding_range(params)
      when "textDocument/selectionRange"       then selection_range(params)
      when "textDocument/definition"           then definition(params)
      when "textDocument/declaration"          then definition(params)
      when "textDocument/typeDefinition"       then type_definition(params)
      when "textDocument/hover"                then hover(params)
      when "textDocument/documentLink"         then document_link(params)
      when "textDocument/documentHighlight"    then document_highlight(params)
      when "textDocument/references"           then references(params)
      when "textDocument/prepareRename"        then prepare_rename(params)
      when "textDocument/rename"               then rename(params)
      when "textDocument/completion"           then completion(params)
      when "textDocument/inlayHint"            then inlay_hint(params)
      when "textDocument/signatureHelp"        then signature_help(params)
      when "textDocument/implementation"       then implementation(params)
      when "textDocument/formatting"           then formatting(params)
      when "textDocument/rangeFormatting"      then range_formatting(params)
      when "textDocument/prepareCallHierarchy" then prepare_call_hierarchy(params)
      when "callHierarchy/outgoingCalls"       then outgoing_calls(params)
      when "callHierarchy/incomingCalls"       then incoming_calls(params)
      when "textDocument/prepareTypeHierarchy" then prepare_type_hierarchy(params)
      when "textDocument/codeAction"           then code_action(params)
      when "typeHierarchy/supertypes"          then type_hierarchy(params, super: true)
      when "typeHierarchy/subtypes"            then type_hierarchy(params, super: false)
      when "textDocument/semanticTokens/full"  then semantic_tokens(params, nil)
      when "textDocument/semanticTokens/range" then semantic_tokens(params, params["range"])
      else
        raise ResponseError.new(ErrorCode::MethodNotFound, "unhandled method #{method}")
      end
    end

    # -- handlers -------------------------------------------------------------

    private def document_symbol(params : JSON::Any) : Array(DocumentSymbol)
      state = document(params)
      @session.document_symbols(state).map { |s| document_symbol_of(s, state) }
    end

    private def document_symbol_of(s : IDE::SymbolInfo, state : FileState) : DocumentSymbol
      DocumentSymbol.new(
        name: s.name,
        kind: SYMBOL_KINDS[s.kind],
        range: range_json(state, s.range),
        selection_range: range_json(state, s.selection_range),
        children: s.children.map { |c| document_symbol_of(c, state) },
        detail: s.detail,
      )
    end

    private def workspace_symbol(params : JSON::Any) : Array(WorkspaceSymbol)
      query = params["query"]?.try(&.as_s) || ""
      symbols = @session.workspace_symbols(query)
      # Let the reader deliver cancellations before loading line indexes.
      @inbox.try(&.foreground_checkpoint)
      symbols.compact_map do |s|
        loc = location_json(s.location) || next
        WorkspaceSymbol.new(s.name, SYMBOL_KINDS[s.kind], s.container, loc)
      end
    end

    private def folding_range(params : JSON::Any) : Array(FoldingRange)
      @session.folding_ranges(document(params)).map do |f|
        FoldingRange.new(f.start_line, f.end_line, f.comment ? "comment" : nil)
      end
    end

    private def selection_range(params : JSON::Any) : Array(SelectionRange)
      state = document(params)
      params["positions"].as_a.map do |pos|
        off = offset(state, pos)
        ranges = @session.selection_ranges(state, off)
        # Build the linked list outermost-first.
        result = nil.as(SelectionRange?)
        ranges.reverse_each do |r|
          result = SelectionRange.new(range_json(state, r), result)
        end
        result || SelectionRange.new(range_json(state, TextRange.empty(off)))
      end
    end

    private def definition(params : JSON::Any) : Array(Location)
      state = document(params)
      off = offset(state, params["position"])
      @session.definition(state, off).compact_map { |loc| location_json(loc) }
    end

    private def hover(params : JSON::Any) : Hover?
      state = document(params)
      off = offset(state, params["position"])
      info = @session.hover(state, off, aliases: @settings.bool("inlayHints.aliases")) || return nil
      Hover.new(MarkupContent.new(info.markdown), range_json(state, info.range))
    end

    private def document_link(params : JSON::Any) : Array(DocumentLink)
      state = document(params)
      @session.document_links(state).map do |l|
        DocumentLink.new(range_json(state, l.range), vfs.client_uri(VFS.uri_for(l.target)))
      end
    end

    # DocumentHighlightKind: 2 read, 3 write.
    private def document_highlight(params : JSON::Any) : Array(DocumentHighlight)
      state = document(params)
      off = offset(state, params["position"])
      @session.document_highlights(state, off).map do |h|
        DocumentHighlight.new(range_json(state, h.range), h.write ? 3 : 2)
      end
    end

    # Locals by binding; methods, types and constants across the workspace by
    # identity (`IDE::References`). Possible references only with
    # `initializationOptions.references.includePossible`.
    private def references(params : JSON::Any) : Array(Location)
      state = document(params)
      off = offset(state, params["position"])
      include_decl = params.dig?("context", "includeDeclaration").try(&.as_bool) != false
      refs = begin
        @session.references(
          state,
          off,
          include_declaration: include_decl,
          include_possible: include_possible?,
          max_candidates: max_candidates,
          on_progress: job_progress_callback,
        )
      rescue ex : IDE::CandidateLimit
        raise ResponseError.new(ErrorCode::RequestFailed, ex.message || "too many candidate files")
      end
      refs.compact_map { |r| location_json(IDE::Location.new(r.file, r.range)) }
    end

    private def include_possible? : Bool
      @settings.bool("references.includePossible")
    end

    private def max_candidates : Int32
      @settings.int("budgets.maxCandidates").to_i
    end

    private def job_progress_callback : Proc(String, FileId?, Nil)
      ->(progress : String, file : FileId?) do
        if job = Job.current
          job.progress = progress unless progress.empty?
          file.try { |f| job.read(f) }
          job.checkpoint
        end
        nil
      end
    end

    private def prepare_rename(params : JSON::Any) : PrepareRenameResult
      state = document(params)
      off = offset(state, params["position"])
      outcome = begin
        @session.prepare_rename(state, off, max_candidates: max_candidates, on_progress: job_progress_callback)
      rescue ex : IDE::CandidateLimit
        raise ResponseError.new(ErrorCode::RequestFailed, ex.message || "too many candidate files")
      end
      if err = outcome.error
        raise ResponseError.new(ErrorCode::InvalidRequest, err)
      end
      r = outcome.range || raise ResponseError.new(ErrorCode::InvalidRequest, "nothing to rename here")
      PrepareRenameResult.new(range_json(state, r), outcome.placeholder || state.text.byte_slice(r.start, r.size))
    end

    private def rename(params : JSON::Any) : WorkspaceEdit
      state = document(params)
      off = offset(state, params["position"])
      new_name = params["newName"].as_s
      outcome = begin
        @session.rename(state, off, new_name, max_candidates: max_candidates, on_progress: job_progress_callback)
      rescue ex : IDE::CandidateLimit
        raise ResponseError.new(ErrorCode::RequestFailed, ex.message || "too many candidate files")
      end
      if err = outcome.error
        code = outcome.invalid_name ? ErrorCode::InvalidParams : ErrorCode::InvalidRequest
        raise ResponseError.new(code, err)
      end
      changes = {} of String => Array(TextEdit)
      outcome.edits.not_nil!.each do |file, edits|
        uri = vfs.client_uri(file)
        li = vfs.line_index_for(file) || next
        list = changes[uri] ||= [] of TextEdit
        edits.each { |(r, text)| list << TextEdit.new(range_json(li, r), text) }
      end
      WorkspaceEdit.new(changes)
    end

    private def semantic_tokens(params : JSON::Any, range : JSON::Any?) : SemanticTokens
      state = document(params)
      byte_range = range.try do |r|
        TextRange.new(offset(state, r["start"]), offset(state, r["end"]))
      end
      tokens = @session.semantic_tokens(state, byte_range)
      SemanticTokens.new(IDE::SemanticTokens.encode(tokens, state.line_index, @encoding))
    end

    COMPLETION_KINDS = {
      IDE::CompletionKind::Method => 2, IDE::CompletionKind::Function => 3, IDE::CompletionKind::Variable => 6,
      IDE::CompletionKind::Field => 5, IDE::CompletionKind::Class => 7, IDE::CompletionKind::Struct => 22,
      IDE::CompletionKind::Module => 9, IDE::CompletionKind::Enum => 13, IDE::CompletionKind::EnumMember => 20,
      IDE::CompletionKind::Constant => 21, IDE::CompletionKind::Keyword => 14, IDE::CompletionKind::Snippet => 15,
      IDE::CompletionKind::Macro => 3, IDE::CompletionKind::File => 17, IDE::CompletionKind::Annotation => 8,
    }

    private def completion(params : JSON::Any) : CompletionList
      state = document(params)
      off = offset(state, params["position"])
      opts = IDE::CompletionOptions.new(snippets: snippet_support?, setter_snippets: @settings.bool("completion.setterSnippets"),
        block_snippets: @settings.bool("completion.blockSnippets"), block_style: @settings.string?("completion.blockStyle") || "braces",
        do_snippet: @settings.bool("completion.doSnippet"), case_snippets: @settings.bool("completion.caseSnippets"),
        definition_snippets: @settings.bool("completion.definitionSnippets"),
        control_flow_snippets: @settings.bool("completion.controlFlowSnippets"))
      trigger = params.dig?("context", "triggerCharacter").try(&.as_s?)
      items = @session.completion(state, off, opts, trigger)
      CompletionList.new(
        is_incomplete: items.size >= IDE::Completion::MAX_ITEMS,
        items: items.map { |i| completion_item_json(state, i) },
      )
    end

    # Optional fields are omitted, not `null`: clients index them
    # (Neovim's `vim.lsp.completion` fails on `"textEdit": null`).
    private def completion_item_json(state : FileState, i : IDE::CompletionItem) : CompletionItem
      text_edit = i.edit_range.try { |r| TextEdit.new(range_json(state, r), i.insert_text || i.label) }
      CompletionItem.new(
        label: i.label,
        kind: COMPLETION_KINDS[i.kind],
        detail: i.detail,
        documentation: i.documentation.try { |d| MarkupContent.new(d) },
        sort_text: i.sort_text,
        filter_text: i.filter_text,
        text_edit: text_edit,
        insert_text: text_edit ? nil : i.insert_text,
        insert_text_format: i.snippet ? 2 : nil,
        insert_text_mode: (i.adjust_indent && adjust_indentation_support?) ? 2 : nil,
      )
    end

    # `insertTextMode: adjustIndentation` (2) is the LSP default for
    # clients that don't list modes; send it only to those that list it.
    private def adjust_indentation_support? : Bool
      modes = @client_capabilities.dig?("textDocument", "completion", "completionItem", "insertTextModeSupport", "valueSet").try(&.as_a?)
      !!modes.try(&.any? { |m| m.as_i64? == 2 })
    end

    private def snippet_support? : Bool
      @client_capabilities.dig?("textDocument", "completion", "completionItem", "snippetSupport").try(&.as_bool?) || false
    end

    private def implementation(params : JSON::Any)
      state = document(params)
      off = offset(state, params["position"])
      @session.implementation(state, off).compact_map { |loc| location_json(loc) }
    end

    private def type_definition(params : JSON::Any)
      state = document(params)
      off = offset(state, params["position"])
      @session.type_definition(state, off).compact_map { |loc| location_json(loc) }
    end

    private def prepare_call_hierarchy(params : JSON::Any)
      state = document(params)
      off = offset(state, params["position"])
      res = @session.prepare_call_hierarchy(state, off) || return nil
      items, map = res
      items.compact_map { |it| call_item_json(it, map) }
    end

    private def outgoing_calls(params : JSON::Any) : Array(CallHierarchyOutgoingCall)
      data = params["item"]["data"]?
      uri = params["item"]["uri"].as_s
      state = @session.document(uri) || return [] of CallHierarchyOutgoingCall
      start = data.try(&.["start"]?.try(&.as_i64.to_u32)) || offset(state, params["item"]["selectionRange"]["start"])
      calls, map = @session.outgoing_calls(state, start)
      calls.compact_map do |c|
        to = call_item_json(c.target, map) || next
        CallHierarchyOutgoingCall.new(to, c.ranges.map { |r| range_json(state, r) })
      end
    end

    private def incoming_calls(params : JSON::Any) : Array(CallHierarchyIncomingCall)
      data = params["item"]["data"]?
      uri = params["item"]["uri"].as_s
      state = @session.document(uri) || return [] of CallHierarchyIncomingCall
      start = data.try(&.["start"]?.try(&.as_i64.to_u32)) || offset(state, params["item"]["selectionRange"]["start"])
      groups = begin
        @session.incoming_calls(state, start, max_candidates: max_candidates, on_progress: job_progress_callback)
      rescue ex : IDE::CandidateLimit
        raise ResponseError.new(ErrorCode::RequestFailed, ex.message || "too many candidate files")
      end
      groups.compact_map do |g|
        from = if caller = g.caller
                 call_item_json(caller, g.def_map)
               else
                 file_item_json(g.file)
               end
        from || next
        CallHierarchyIncomingCall.new(from, g.ranges.map { |r| range_json(g.file, r) })
      end
    end

    # Top-level code of a file as a call hierarchy item.
    private def file_item_json(state : FileState) : CallHierarchyItem
      path = VFS.path_for(state.uri) || state.uri
      CallHierarchyItem.new(
        name: File.basename(path),
        kind: 1, # File
        detail: "top level",
        uri: vfs.client_uri(state.id),
        range: range_json(state, TextRange.new(0_u32, state.text.bytesize.to_u32)),
        selection_range: range_json(state, TextRange.new(0_u32, 0_u32)),
        data: CallHierarchyItemData.new(-1_i64),
      )
    end

    # -- type hierarchy -----------------------------------------------------------

    private def prepare_type_hierarchy(params : JSON::Any) : Array(TypeHierarchyItem)?
      state = document(params)
      off = offset(state, params["position"])
      entry = @session.prepare_type_hierarchy(state, off, max_candidates: max_candidates, on_progress: job_progress_callback) || return nil
      item = type_item_json(entry) || return nil
      [item]
    end

    private def type_hierarchy(params : JSON::Any, super is_super : Bool) : Array(TypeHierarchyItem)
      data = params["item"]["data"]
      file = FileId.new(data["file"].as_i.to_u32)
      name = data["name"].as_s
      private_file = data["private_file"]?.try(&.as_i?).try { |pf| FileId.new(pf.to_u32) }
      entries = is_super ? @session.type_hierarchy_supertypes(file, name, private_file) : @session.type_hierarchy_subtypes(file, name, private_file)
      entries.compact_map { |e| type_item_json(e) }
    end

    TYPE_SYMBOL_KINDS = {
      Semantics::TypeKind::Module => 2, Semantics::TypeKind::Class => 5, Semantics::TypeKind::Struct => 23,
      Semantics::TypeKind::Enum => 10, Semantics::TypeKind::Lib => 3, Semantics::TypeKind::Annotation => 5,
      Semantics::TypeKind::CStruct => 23, Semantics::TypeKind::CUnion => 23,
    }

    private def type_item_json(entry : IDE::TypeHierarchyEntry) : TypeHierarchyItem?
      site = entry.site
      loc = location_json(IDE::Location.new(site.file, site.item.name_range)) || return nil
      whole = location_json(IDE::Location.new(site.file, site.item.range)) || return nil
      TypeHierarchyItem.new(
        name: entry.name,
        kind: TYPE_SYMBOL_KINDS[entry.kind]? || 5,
        detail: entry.declaration_count > 1 ? "#{entry.declaration_count} declarations" : nil,
        uri: loc.uri,
        range: whole.range,
        selection_range: loc.range,
        data: TypeHierarchyItemData.new(entry.name, entry.view_file.value, entry.private_file.try(&.value)),
      )
    end

    # *map*: the DefMap the item's owner TypeId comes from.
    private def call_item_json(item : IDE::CallItem, map : Semantics::DefMap) : CallHierarchyItem?
      uri = vfs.client_uri(item.site.file)
      state = @session.document(vfs.uri(item.site.file)) || return nil
      it = item.site.item
      owner = map[item.owner].full_name
      CallHierarchyItem.new(
        name: it.name,
        kind: 6, # Method
        detail: owner.empty? ? it.signature.to_s : "#{owner}#{it.signature.try(&.receiver) ? "." : "#"}#{it.name}#{it.signature}",
        uri: uri,
        range: range_json(state, it.range),
        selection_range: range_json(state, it.name_range),
        data: CallHierarchyItemData.new(it.range.start.to_i64),
      )
    end

    private def signature_help(params : JSON::Any) : SignatureHelp?
      state = document(params)
      off = offset(state, params["position"])
      res = @session.signature_help(state, off) || return nil
      sigs = res.signatures.map do |s|
        SignatureInformation.new(
          label: s.label,
          parameters: s.parameters.map { |p| ParameterInformation.new({p.label[0], p.label[1]}) },
          documentation: s.documentation.try { |d| MarkupContent.new(d) },
          active_parameter: s.active_parameter,
        )
      end
      SignatureHelp.new(
        signatures: sigs,
        active_signature: res.active_signature,
        active_parameter: res.signatures[res.active_signature]?.try(&.active_parameter),
      )
    end

    private def inlay_hint(params : JSON::Any) : Array(InlayHint)
      state = document(params)
      r = params["range"]
      range = TextRange.new(offset(state, r["start"]), offset(state, r["end"]))
      return [] of InlayHint unless @settings.bool("inlayHints.enabled")
      kinds = IDE::InlayHintKinds.new(@settings.bool("inlayHints.locals"), @settings.bool("inlayHints.blockParams"),
        @settings.bool("inlayHints.returnTypes"), @settings.bool("inlayHints.aliases"), @settings.bool("inlayHints.ivars"),
        @settings.int("inlayHints.maxTypeLength").clamp(0_i64, Int32::MAX.to_i64).to_i32,
        @settings.bool("inlayHints.shortenTypes"))
      @session.inlay_hints(state, range, kinds).map do |h|
        p = state.line_index.position(h.offset, @encoding)
        InlayHint.new(Position.new(p.line, p.column), h.label)
      end
    end

    # -- helpers --------------------------------------------------------------

    private def typing_churn_stats
      @session.typing_churn_stats
    end

    private def reset_typing_perf_telemetry : Nil
      @session.reset_typing_perf_telemetry
    end

    private def typing(state : FileState) : IDE::Typing
      @session.typing(state, index)
    end

    private def document(params : JSON::Any) : FileState
      uri = params.dig("textDocument", "uri").as_s
      @session.document(uri) ||
        raise ResponseError.new(ErrorCode::InvalidParams, "unknown document #{uri}")
    end

    private def offset(state : FileState, pos : JSON::Any) : UInt32
      state.line_index.offset(position(pos), @encoding)
    end

    private def range_json(state : FileState, r : TextRange) : Range
      range_json(state.line_index, r)
    end

    private def range_json(index : LineIndex, r : TextRange) : Range
      a = index.position(r.start, @encoding)
      b = index.position(r.end, @encoding)
      Range.new(Position.new(a.line, a.column), Position.new(b.line, b.column))
    end

    private def location_json(loc : IDE::Location) : Location?
      if loc.range.start == 0_u32 && loc.range.end == 0_u32
        zero = Position.new(0_u32, 0_u32)
        return Location.new(vfs.client_uri(loc.file), Range.new(zero, zero))
      end
      index = vfs.line_index_for(loc.file) || return nil
      Location.new(vfs.client_uri(loc.file), range_json(index, loc.range))
    end
  end
end
