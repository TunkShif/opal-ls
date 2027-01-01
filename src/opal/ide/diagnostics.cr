require "../workspace/index"
require "../runtime/cooperative"
require "./typing"

module Opal::IDE
  enum DiagnosticSeverity : Int32
    Error       = 1
    Warning     = 2
    Information = 3
    Hint        = 4
  end

  enum DiagnosticTag : Int32
    Unnecessary = 1
    Deprecated  = 2
  end

  # Three-state evidence classification enforced by every native diagnostic
  # rule so incomplete, capped, or macro-obscured constructs abstain instead
  # of producing speculative errors:
  # - `Accepted`: construct verified valid.
  # - `Rejected`: proven violation with complete evidence -> emits diagnostic.
  # - `Incomplete`: missing/capped/ambiguous evidence -> abstains silently.
  enum RuleEvidence
    Accepted
    Rejected
    Incomplete
  end

  record DiagnosticRelated,
    file : FileId,
    range : TextRange,
    message : String

  record Diagnostic,
    range : TextRange,
    severity : DiagnosticSeverity,
    code : String,
    message : String,
    related : Array(DiagnosticRelated) = [] of DiagnosticRelated,
    tags : Array(DiagnosticTag) = [] of DiagnosticTag

  record DiagnosticsOptions,
    enabled : Bool = true,
    disabled_rules : Set(String) = Set(String).new,
    max_tier : Int32 = 5 do
    def rule_enabled?(code : String, tier : Int32 = 1) : Bool
      enabled && tier <= max_tier && !disabled_rules.includes?(code)
    end
  end

  # Rule-evaluation telemetry collected during a diagnostic pass (used by
  # `tools/probes/diag_audit.cr` and specs to verify zero false positives and
  # track abstention causes).
  class DiagnosticAudit
    getter accepted : Int32 = 0
    getter rejected : Int32 = 0
    getter incomplete : Int32 = 0
    getter by_rule = Hash(String, Int32).new(0)
    getter incomplete_by_rule = Hash(String, Int32).new(0)
    getter incomplete_reasons = Hash(String, Int32).new(0)

    # Move a completed check into the scan total. A cancelled check never
    # contributes partial evidence or duplicate findings on retry.
    def consume(batch : DiagnosticAudit) : Nil
      @accepted += batch.accepted
      @rejected += batch.rejected
      @incomplete += batch.incomplete
      batch.by_rule.each { |k, v| @by_rule[k] += v }
      batch.incomplete_by_rule.each { |k, v| @incomplete_by_rule[k] += v }
      batch.incomplete_reasons.each { |k, v| @incomplete_reasons[k] += v }
      batch.clear
    end

    protected def clear : Nil
      @accepted = @rejected = @incomplete = 0
      @by_rule.clear
      @incomplete_by_rule.clear
      @incomplete_reasons.clear
    end

    def record(evidence : RuleEvidence, code : String, reason : String? = nil) : Nil
      case evidence
      in .accepted?
        @accepted += 1
      in .rejected?
        @rejected += 1
        @by_rule[code] += 1
      in .incomplete?
        @incomplete += 1
        @incomplete_by_rule[code] += 1
        @incomplete_reasons[reason || code] += 1
      end
    end
  end

  record DiagnosticsResult,
    diagnostics : Array(Diagnostic),
    audit : DiagnosticAudit

  # Protocol-free native diagnostic engine over `FileState`, `Workspace::Index`,
  # and (for later tiers) `IDE::Bodies` / `IDE::Typing`. Shared directly by the
  # native LSP server and the WASM target (`src/opal/ide.cr`).
  class Diagnostics
    RULE_SYNTAX_ERROR       = "syntax.error"
    RULE_UNRESOLVED_REQUIRE = "workspace.unresolved_require"

    MAX_SYNTAX_ERRORS = 50

    def initialize(
      @state : FileState,
      @index : Workspace::Index,
      @options : DiagnosticsOptions = DiagnosticsOptions.new,
      @bodies : Types::Bodies? = nil,
      @typing : Typing? = nil,
      @reads : Set(Types::Summaries::Read)? = nil,
      @semantic_only : Bool = false,
      @on_complete : Proc(Bool, Nil)? = nil,
    )
    end

    getter? complete_reads = true

    private def infer_for_diagnostics(typing : Typing, body : HIR::Body) : Types::InferResult
      result = typing.infer_body(@state, body, collect_reads: @reads)
      @complete_reads = false unless result.complete?
      result
    end

    private def resolve_bodies : Types::Bodies
      @bodies ||= Types::Bodies.new(@state)
    end

    # A suspended scan already owns its engine. Reuse that exact map
    # even when other requests have since evicted it from the index.
    private def diagnostic_map : Semantics::DefMap
      @typing.try(&.def_map) || @index.def_map_for(@state.id)
    end

    private def resolve_typing : Typing
      @typing ||= Typing.new(@index.def_map_for(@state.id), @index.vfs, @index.project.crystal_version)
    end

    # One scan belongs to one immutable document and program generation.
    # Re-enter only after unwinding the solver. The sequence of checks is
    # stable for that snapshot, so completed bodies need no inference replay.
    getter completed_checks = 0
    @position = 0
    @result = DiagnosticsResult.new([] of Diagnostic, DiagnosticAudit.new)
    @batch = DiagnosticAudit.new
    @method_nodes : Array(Syntax::Node)?

    # Jump over the committed prefix in constant time even on large files.
    private def check_methods(*, include_file : Bool = false, & : Syntax::Node?, Array(Diagnostic), DiagnosticAudit ->) : Nil
      nodes = @method_nodes ||= collect_diagnostic_method_defs(@state.tree.root)
      offset = include_file ? 1 : 0
      count = nodes.size + offset
      first = Math.min(@completed_checks - @position, count)
      @position += first
      (first...count).each do |i|
        check { |diags, audit| yield i < offset ? nil : nodes[i - offset], diags, audit }
      end
    end

    private def check(& : Array(Diagnostic), DiagnosticAudit ->) : Nil
      @position += 1
      return if @position <= @completed_checks
      diags = @result.diagnostics
      start = diags.size
      begin
        Cooperative.checkpoint
        yield diags, @batch
      rescue ex : Cooperative::Abort
        diags.pop(diags.size - start)
        @batch = DiagnosticAudit.new
        raise ex
      end
      @result.audit.consume(@batch)
      @completed_checks = @position
    end

    def run : DiagnosticsResult
      return @result unless @options.enabled
      @position = 0
      unless @semantic_only
        check { |d, a| check_syntax(d, a) } if @options.rule_enabled?(RULE_SYNTAX_ERROR)
        check { |d, a| check_requires(d, a) } if @options.rule_enabled?(RULE_UNRESOLVED_REQUIRE)
      end
      if @options.max_tier >= 2
        check { |d, a| check_declarations(d, a) }
        check { |d, a| check_control_flow(d, a) }
      end
      check { |d, a| check_macros(d, a) } if @options.max_tier >= 3
      if @options.max_tier >= 4
        check_calls
        check { |d, a| check_names(d, a) }
      end
      check_types if @options.max_tier >= 5
      @result.diagnostics.sort_by! { |d| {d.range.start, d.range.end, d.code, d.message} }
      @on_complete.try &.call(@complete_reads)
      @result
    end

    # -- Tier 1A: Syntax errors (`syntax.error`) ------------------------------

    # Recovery can put an unfinished argument beside a clean call, or
    # beside an enclosing statement ending at that call (x = obj.f :).
    # Only horizontal whitespace may separate the call from the error.
    private def incomplete_call_syntax?(node : Syntax::Node) : Bool
      return true if node.has_error?
      return false unless @state.tree.has_error?
      stop = node.end_byte
      loop do
        if sibling = node.next_sibling
          return false unless sibling.error? || sibling.missing?
          return false if sibling.start_byte < stop
          return (stop...sibling.start_byte).all? do |i|
            @state.text.byte_at(i.to_i).in?(32, 9)
          end
        end
        node = node.parent || return false
        return false unless node.end_byte == stop
      end
    end

    private def check_syntax(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      tree = @state.tree
      seen_lines = Set(UInt32).new
      found = 0

      if tree.has_error?
        found += collect_cst_errors(tree.root, diags, audit, seen_lines, found)
      else
        # Active plain `{% if %}` branches are parsed on demand by Crystal;
        # inactive branches are skipped by the compiler and never checked.
        found += collect_active_branch_errors(tree, tree.root, @index.project.flags, diags, audit, seen_lines, found)
      end

      audit.record(RuleEvidence::Accepted, RULE_SYNTAX_ERROR) if found == 0
    end

    private def collect_cst_errors(
      root : Syntax::Node,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      seen_lines : Set(UInt32),
      count : Int32,
    ) : Int32
      added = 0
      root.walk do |node|
        Cooperative.checkpoint
        break false if count + added >= MAX_SYNTAX_ERRORS
        if node.error?
          if known_grammar_gap_error?(node)
            audit.record(RuleEvidence::Incomplete, RULE_SYNTAX_ERROR, "syntax.known_grammar_gap")
            next false
          end
          range = clamp_error_range(node)
          line = @state.line_index.line_of(range.start)
          if seen_lines.add?(line)
            msg = error_message(node)
            diags << Diagnostic.new(range, DiagnosticSeverity::Error, RULE_SYNTAX_ERROR, msg)
            audit.record(RuleEvidence::Rejected, RULE_SYNTAX_ERROR)
            added += 1
          end
          next false
        elsif node.missing?
          if known_grammar_gap_error?(node)
            audit.record(RuleEvidence::Incomplete, RULE_SYNTAX_ERROR, "syntax.known_grammar_gap")
            next false
          end
          range = clamp_missing_range(node)
          line = @state.line_index.line_of(range.start)
          if seen_lines.add?(line)
            msg = missing_message(node)
            diags << Diagnostic.new(range, DiagnosticSeverity::Error, RULE_SYNTAX_ERROR, msg)
            audit.record(RuleEvidence::Rejected, RULE_SYNTAX_ERROR)
            added += 1
          end
          next false
        end
        node.has_error?
      end
      added
    end

    # Known `tree-sitter-crystal` grammar limitations on valid Crystal code
    # (never report as user syntax errors; abstain as `Incomplete`):
    # 1. `x || return { ... }` / `next { ... }` / `break { ... }`: expression-
    #    position jump parses as a `call` whose following tuple/hash literal is
    #    misread as a `{ ... }` block.
    # 2. Escaped macro tags `\{% ... %}` containing nested `{{ ... }}` (#105).
    private def known_grammar_gap_error?(node : Syntax::Node) : Bool
      if node.error? && node.text.matches?(/(?:\|\||&&)\s*(?:return|next|break)\s*\{/)
        return true
      end
      cur = node.parent
      while cur
        case cur.kind
        when .block?
          if cur.text.starts_with?('{') && (call = cur.parent) && call.kind.call?
            if call.field(Syntax::Field::Receiver).nil? &&
               (m = call.field(Syntax::Field::Method)) &&
               m.text.in?("return", "next", "break")
              return true
            end
          end
        when .macro_if?, .macro_unless?, .macro_elsif?, .macro_else?, .macro_for?, .macro_begin?
          sb = cur.start_byte
          if sb > 0 && @state.text.byte_at?(sb.to_i - 1) == '\\'.ord
            return true
          end
        end
        cur = cur.parent
      end
      false
    end

    private def collect_active_branch_errors(
      tree : Syntax::Tree,
      root : Syntax::Node,
      flags : Set(String),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      seen_lines : Set(UInt32),
      count : Int32,
    ) : Int32
      added = 0
      root.walk do |node|
        Cooperative.checkpoint
        break false if count + added >= MAX_SYNTAX_ERRORS
        # Do not re-parse macro templates or C `lib` declarations as standalone
        # top-level Crystal statements: `{% if %}` inside these produces syntax
        # fragments (comma-separated params/args, `| Type`, `fun ...`).
        case node.kind
        when .macro_def?, .macro_begin?, .macro_for?, .lib_def?, .c_struct_def?, .union_def?
          next false
        when .macro_if?, .macro_unless?
          if node.parent.try(&.kind.expressions?)
            added += check_macro_if_errors(tree, node, flags, diags, audit, seen_lines, count + added)
          else
            audit.record(RuleEvidence::Incomplete, RULE_SYNTAX_ERROR, "syntax.macro_if_fragment")
          end
          next false
        end
        true
      end
      added
    end

    private def check_macro_if_errors(
      tree : Syntax::Tree,
      node : Syntax::Node,
      flags : Set(String),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      seen_lines : Set(UInt32),
      count : Int32,
    ) : Int32
      cond_node = node.field(Syntax::Field::Cond) || return 0
      cond = Items::Cond.parse(cond_node)
      cond = Items::Cond::Not.new(cond) if node.kind.macro_unless?
      val = cond.eval(flags)
      if val.nil?
        audit.record(RuleEvidence::Incomplete, RULE_SYNTAX_ERROR, "syntax.unknown_macro_cond")
        return 0
      end
      if val
        if body = node.field(Syntax::Field::Then)
          return check_branch_body_errors(tree, body, diags, audit, seen_lines, count)
        end
        return 0
      end
      if alt = node.field(Syntax::Field::Else)
        case alt.kind
        when .macro_elsif?
          return check_macro_if_errors(tree, alt, flags, diags, audit, seen_lines, count)
        when .macro_else?
          if body = alt.field(Syntax::Field::Body)
            return check_branch_body_errors(tree, body, diags, audit, seen_lines, count)
          end
        end
      end
      0
    end

    private def check_branch_body_errors(
      tree : Syntax::Tree,
      body : Syntax::Node,
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
      seen_lines : Set(UInt32),
      count : Int32,
    ) : Int32
      branch = tree.macro_branch(body) || return 0
      return 0 unless branch.has_error?
      collect_cst_errors(branch.root, diags, audit, seen_lines, count)
    end

    private def clamp_error_range(node : Syntax::Node) : TextRange
      bytesize = @state.text.bytesize.to_u32
      start = Math.min(node.start_byte, bytesize)
      stop = Math.min(node.end_byte, bytesize)
      if stop <= start
        line_end = @state.line_index.line_range(@state.line_index.line_of(start)).end
        stop = start < line_end ? Math.min(start + 1_u32, bytesize) : start
        return TextRange.new(start, stop)
      end
      start_line = @state.line_index.line_of(start)
      end_line = @state.line_index.line_of(stop - 1_u32)
      if end_line > start_line
        # Clamp multi-line ERROR spans to the first line so unclosed blocks do
        # not squiggle hundreds of valid downstream lines.
        line_end = @state.line_index.line_range(start_line).end
        stop = line_end > start ? line_end : start
      end
      TextRange.new(start, stop)
    end

    private def clamp_missing_range(node : Syntax::Node) : TextRange
      bytesize = @state.text.bytesize.to_u32
      pos = Math.min(node.start_byte, bytesize)
      TextRange.new(pos, pos)
    end

    private def error_message(node : Syntax::Node) : String
      raw = node.text
      first_line = raw.each_line.first?.try(&.strip) || ""
      if !first_line.empty? && first_line.size <= 32 && !first_line.includes?('\n')
        "syntax error: unexpected '#{first_line}'"
      else
        "syntax error"
      end
    end

    private def missing_message(node : Syntax::Node) : String
      tok = node.type
      return "syntax error: unexpected end of input" if tok.empty? || tok == "ERROR"
      if tok.bytesize <= 16 && !tok.includes?('_')
        "syntax error: expected '#{tok}'"
      else
        "syntax error: missing #{tok.gsub('_', ' ')}"
      end
    end

    # -- Tier 1B: Unresolved requires (`workspace.unresolved_require`) --------

    private def check_requires(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      file_path = VFS.path_for(@state.uri)
      unless file_path
        audit.record(RuleEvidence::Incomplete, RULE_UNRESOLVED_REQUIRE, "require.no_file_path")
        return
      end

      items = @index.entry?(@state.id).try(&.items) || Items::Lower.lower(@state.tree)
      flags = @index.project.flags
      has_stdlib = !@index.project.stdlib_dir.nil?

      items.requires.each do |req|
        Cooperative.checkpoint
        cond_val = Items::Cond.all(req.conditions, flags)
        if cond_val == false
          audit.record(RuleEvidence::Accepted, RULE_UNRESOLVED_REQUIRE)
          next
        elsif cond_val.nil?
          audit.record(RuleEvidence::Incomplete, RULE_UNRESOLVED_REQUIRE, "require.unknown_cond")
          next
        end

        node = @state.tree.node_at(req.range.start, req.range.end, named: true)
        if node && node.has_error?
          audit.record(RuleEvidence::Incomplete, RULE_UNRESOLVED_REQUIRE, "require.syntax_error")
          next
        end
        if req.path.empty? || (node && dynamic_require?(node))
          audit.record(RuleEvidence::Incomplete, RULE_UNRESOLVED_REQUIRE, "require.dynamic_path")
          next
        end

        if @index.require_found?(req.path, file_path)
          audit.record(RuleEvidence::Accepted, RULE_UNRESOLVED_REQUIRE)
        elsif !req.path.starts_with?('.') && !has_stdlib
          audit.record(RuleEvidence::Incomplete, RULE_UNRESOLVED_REQUIRE, "require.no_stdlib")
        else
          range = require_highlight_range(node, req.range)
          diags << Diagnostic.new(
            range: range,
            severity: DiagnosticSeverity::Error,
            code: RULE_UNRESOLVED_REQUIRE,
            message: "can't find file '#{req.path}'",
          )
          audit.record(RuleEvidence::Rejected, RULE_UNRESOLVED_REQUIRE)
        end
      end
    end

    private def dynamic_require?(node : Syntax::Node) : Bool
      found = false
      node.walk do |n|
        if n.kind.interpolation? || n.kind.macro_expression? || n.kind.macro_statement?
          found = true
          next false
        end
        true
      end
      found
    end

    private def require_highlight_range(node : Syntax::Node?, fallback : TextRange) : TextRange
      if n = node
        if n.kind.require? && (arg = n.named_child(0))
          return arg.range
        end
      end
      fallback
    end
  end
end

require "./diagnostics/declarations"
require "./diagnostics/control_flow"
require "./diagnostics/macros"
require "./diagnostics/calls"
require "./diagnostics/names"
require "./diagnostics/types"
