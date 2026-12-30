module Opal::IDE
  class Diagnostics
    RULE_INVALID_JUMP = "flow.invalid_jump"

    private enum JumpScope
      FileTop
      Def
      Proc
      Loop
      Block
      Ensure
    end

    private def check_control_flow(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      return unless @options.rule_enabled?(RULE_INVALID_JUMP, tier: 2)
      check_invalid_jumps(diags, audit)
    end

    private def check_invalid_jumps(diags : Array(Diagnostic), audit : DiagnosticAudit) : Nil
      stack = [JumpScope::FileTop]
      walk_jump_node(@state.tree.root, stack, diags, audit)
    end

    private def walk_jump_node(
      node : Syntax::Node,
      stack : Array(JumpScope),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      Cooperative.checkpoint
      case node.kind
      when .macro_def?, .macro_begin?, .macro_for?, .macro_if?, .macro_unless?, .error?
        # Do not check jumps inside macro templates or broken CST recovery spans.
        return
      when .method_def?, .fun_def?
        stack.push(JumpScope::Def)
        walk_jump_children(node, stack, diags, audit)
        stack.pop
        return
      when .proc_node?
        stack.push(JumpScope::Proc)
        # Walk proc's inner `block` directly without pushing `JumpScope::Block`,
        # because `-> { break }` and `-> { next }` are invalid in Crystal.
        if blk = node.field(Syntax::Field::Block)
          walk_jump_children(blk, stack, diags, audit)
        end
        stack.pop
        return
      when .while?, .until?
        if cond = node.field(Syntax::Field::Cond)
          walk_jump_node(cond, stack, diags, audit)
        end
        stack.push(JumpScope::Loop)
        if body = node.field(Syntax::Field::Body)
          walk_jump_node(body, stack, diags, audit)
        end
        stack.pop
        return
      when .block?
        stack.push(JumpScope::Block)
        walk_jump_children(node, stack, diags, audit)
        stack.pop
        return
      when .ensure?
        stack.push(JumpScope::Ensure)
        walk_jump_children(node, stack, diags, audit)
        stack.pop
        return
      when .class_def?, .struct_def?, .module_def?, .enum_def?, .lib_def?
        stack.push(JumpScope::FileTop)
        walk_jump_children(node, stack, diags, audit)
        stack.pop
        return
      when .break?
        check_jump_kind("break", node.range, stack, diags, audit)
        walk_jump_children(node, stack, diags, audit)
        return
      when .next?
        check_jump_kind("next", node.range, stack, diags, audit)
        walk_jump_children(node, stack, diags, audit)
        return
      when .return?
        check_return_jump(node.range, stack, diags, audit)
        walk_jump_children(node, stack, diags, audit)
        return
      when .identifier?
        txt = node.text
        if (txt == "break" || txt == "next") && expr_jump_position?(node)
          check_jump_kind(txt, node.range, stack, diags, audit)
          return
        elsif txt == "return" && expr_jump_position?(node)
          check_return_jump(node.range, stack, diags, audit)
          return
        end
      when .call?
        if node.field(Syntax::Field::Receiver).nil? && node.field(Syntax::Field::Block).nil? &&
           (m = node.field(Syntax::Field::Method)) && expr_jump_position?(node)
          txt = m.text
          if txt == "break" || txt == "next"
            check_jump_kind(txt, node.range, stack, diags, audit)
          elsif txt == "return"
            check_return_jump(node.range, stack, diags, audit)
          end
        end
      end

      walk_jump_children(node, stack, diags, audit)
    end

    private def walk_jump_children(
      node : Syntax::Node,
      stack : Array(JumpScope),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      node.named_children.each do |child|
        walk_jump_node(child, stack, diags, audit)
      end
    end

    # Expression-position `x || break`, `x && next 1`, `cond ? break : x`:
    # `tree-sitter-crystal` parses these as `identifier`/`call` instead of
    # `break`/`next`/`return` nodes.
    private def expr_jump_position?(node : Syntax::Node) : Bool
      parent = node.parent || return false
      case parent.kind
      when .or?, .and?
        true
      when .conditional?
        node == parent.field(Syntax::Field::Then) || node == parent.field(Syntax::Field::Else)
      else
        false
      end
    end

    private def check_jump_kind(
      keyword : String,
      range : TextRange,
      stack : Array(JumpScope),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      i = stack.size - 1
      while i >= 0
        case stack[i]
        in .loop?, .block?
          audit.record(RuleEvidence::Accepted, RULE_INVALID_JUMP)
          return
        in .ensure?
          diags << Diagnostic.new(
            range: range,
            severity: DiagnosticSeverity::Error,
            code: RULE_INVALID_JUMP,
            message: "can't use #{keyword} inside ensure",
          )
          audit.record(RuleEvidence::Rejected, RULE_INVALID_JUMP)
          return
        in .def?, .proc?, .file_top?
          diags << Diagnostic.new(
            range: range,
            severity: DiagnosticSeverity::Error,
            code: RULE_INVALID_JUMP,
            message: "invalid #{keyword}",
          )
          audit.record(RuleEvidence::Rejected, RULE_INVALID_JUMP)
          return
        end
        i -= 1
      end
    end

    private def check_return_jump(
      range : TextRange,
      stack : Array(JumpScope),
      diags : Array(Diagnostic),
      audit : DiagnosticAudit,
    ) : Nil
      i = stack.size - 1
      while i >= 0
        case stack[i]
        in .def?, .proc?
          audit.record(RuleEvidence::Accepted, RULE_INVALID_JUMP)
          return
        in .ensure?
          diags << Diagnostic.new(
            range: range,
            severity: DiagnosticSeverity::Error,
            code: RULE_INVALID_JUMP,
            message: "can't return from ensure",
          )
          audit.record(RuleEvidence::Rejected, RULE_INVALID_JUMP)
          return
        in .file_top?
          diags << Diagnostic.new(
            range: range,
            severity: DiagnosticSeverity::Error,
            code: RULE_INVALID_JUMP,
            message: "can't return from top level",
          )
          audit.record(RuleEvidence::Rejected, RULE_INVALID_JUMP)
          return
        in .loop?, .block?
          i -= 1
        end
      end
    end
  end
end
