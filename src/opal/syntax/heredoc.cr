require "./node"

module Opal::Syntax
  # The body of one branch of a `{% if/unless/elsif/else %}` chain: the
  # `then` field, or a `{% else %}`'s `body`.
  def self.branch_body?(node : Node) : Bool
    return false unless node.kind.expressions?
    owner = node.parent || return false
    case owner.kind
    when .macro_if?, .macro_unless?, .macro_elsif? then owner.field(Field::Then) == node
    when .macro_else?                              then owner.field(Field::Body) == node
    else                                                false
    end
  end

  # True when *line* ends with a line-continuation backslash (outside comments).
  private def self.line_continues?(tree : Tree, line : UInt32) : Bool
    r = tree.line_index.line_range(line)
    stop = r.end
    bytes = tree.text.to_slice
    stop -= 1 if stop > r.start && bytes[stop - 1] == '\r'.ord
    return false unless stop > r.start && bytes[stop - 1] == '\\'.ord
    !tree.root.descendant(stop - 1, stop - 1, named: true).try(&.kind.comment?)
  end

  # Matches a `heredoc_start` node (`<<-END` / `<<-'END'`) to its
  # sibling `heredoc_body` in Crystal's FIFO per-line order (including
  # logical lines joined by `\` line continuations).
  def self.heredoc_body_for(hs : Node) : Node?
    return nil unless hs.kind.heredoc_start?
    tree = hs.tree
    index = tree.line_index
    hs_line = hs.lines[0]
    first_line = hs_line
    while first_line > 0 && line_continues?(tree, first_line - 1)
      first_line -= 1
    end
    last_line = hs_line
    while last_line + 1 < index.line_count && line_continues?(tree, last_line)
      last_line += 1
    end
    logical_start = index.line_range(first_line).start
    logical_end = index.line_range(last_line).end

    k = 0
    tree.root.walk do |n|
      next false if n.end_byte <= logical_start || n.start_byte >= logical_end
      next false if n.kind.heredoc_body? && !n.range.covers?(hs.range)
      k += 1 if n.kind.heredoc_start? && n.start_byte < hs.start_byte
      true
    end

    expected_line = last_line + 1
    seen = 0
    found : Node? = nil
    tree.root.walk do |n|
      next false if found
      next false if n.end_byte <= logical_end
      if n.kind.heredoc_body? && n.start_byte > logical_end
        if n.lines[0] == expected_line
          if seen == k
            found = n
          else
            seen += 1
            expected_line = n.lines[1] + 1
          end
        end
        next false
      end
      true
    end
    found
  end
end
