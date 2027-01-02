require "./ty"

module Opal::Types
  # Parses type expressions as written in restrictions and return types:
  # `Int32`, `Array(String)?`, `A | B`, `{Int32, String}`, `{a: Int32}`,
  # `Int32 -> Nil`, `Foo.class`, `T*`, `UInt8[4]`, `self`, `typeof(...)`.
  #
  # Names resolve through the DefMap from namespace *ns*. Names in
  # *type_params* (e.g. `T` of `Array(T)`, `forall U`) become TypeParams,
  # later substituted by `Subst`. Unresolvable names produce Unknown.
  EMPTY_PARAM_SCOPE = {} of String => TyId

  class TypeExprParser
    # *typeofs* maps `typeof(...)` source slices to their resolved type
    # (body `typeof` expressions, which are value expressions, not types).
    def self.parse(text : String, table : TypeTable, ns : Semantics::TypeId,
                   type_params : Hash(String, TyId) | Enumerable(String) = EMPTY_PARAM_SCOPE, self_type : TyId? = nil,
                   typeofs : Hash(String, TyId)? = nil, *, file : FileId? = nil, structural_patterns : Bool = false) : TyId
      scope = type_params.is_a?(Hash(String, TyId)) ? type_params : to_param_scope(table, ns, type_params)
      new(text, table, ns, scope, self_type, typeofs, file, structural_patterns).run
    end

    # Parses a type expression at the start of *text*, returning the parsed
    # type and the character index immediately after it (without requiring
    # *text* to end). With `path_only: true`, parses only a type path with
    # optional generic arguments (no top-level unions, procs, or postfixes).
    # Returns `{table.unknown, 0}` if *text* does not begin with a type.
    def self.parse_prefix(text : String, table : TypeTable, ns : Semantics::TypeId,
                          type_params : Hash(String, TyId) | Enumerable(String) = EMPTY_PARAM_SCOPE, self_type : TyId? = nil,
                          typeofs : Hash(String, TyId)? = nil, *, path_only : Bool = false,
                          file : FileId? = nil) : {TyId, Int32}
      scope = type_params.is_a?(Hash(String, TyId)) ? type_params : to_param_scope(table, ns, type_params)
      new(text, table, ns, scope, self_type, typeofs, file).run_prefix(path_only)
    end

    private def self.to_param_scope(table : TypeTable, ns : Semantics::TypeId, names : Enumerable(String)) : Hash(String, TyId)
      return EMPTY_PARAM_SCOPE if names.empty?
      owner = ns == Semantics::DefMap::PROGRAM ? nil : ns
      scope = {} of String => TyId
      names.each { |p| scope[p] = table.type_param(p, owner) }
      scope
    end

    @pos = 0

    def initialize(@text : String, @table : TypeTable, @ns : Semantics::TypeId,
                   @type_params : Hash(String, TyId), @self_type : TyId?,
                   @typeofs : Hash(String, TyId)? = nil, @file : FileId? = nil, @structural_patterns : Bool = false)
    end

    def run : TyId
      ty = parse_union
      skip_ws
      @pos == @text.size ? ty : @table.unknown
    rescue IndexError
      @table.unknown
    end

    def run_prefix(path_only : Bool = false) : {TyId, Int32}
      skip_ws
      ty = path_only ? parse_path : parse_union
      {ty, @pos}
    rescue IndexError
      {@table.unknown, 0}
    end

    # union := proc ('|' proc)*
    private def parse_union : TyId
      first = parse_proc
      members = [first]
      while accept('|')
        members << parse_proc
      end
      members.size == 1 ? first : @table.union(members)
    end

    # proc := (postfix (',' postfix)*)? '->' postfix? | postfix
    private def parse_proc : TyId
      skip_ws
      if peek_str("->")
        @pos += 2
        return @table.proc([] of TyId, parse_proc_return)
      end
      first = parse_postfix
      skip_ws
      if peek == ',' && proc_ahead?
        params = [first]
        while accept(',')
          params << parse_postfix
        end
        skip_ws
        expect_str("->")
        return @table.proc(params, parse_proc_return)
      end
      if peek_str("->")
        @pos += 2
        return @table.proc([first], parse_proc_return)
      end
      first
    end

    private def parse_proc_return : TyId
      skip_ws
      return @table.named!("Nil") if @pos >= @text.size || peek.in?(')', ',', '}', '|')
      parse_postfix
    end

    # Is there a `->` at this nesting level before the expression ends?
    private def proc_ahead? : Bool
      depth = 0
      i = @pos
      while i < @text.size
        c = @text[i]
        case c
        when '(', '{', '[' then depth += 1
        when ')', '}', ']'
          return false if depth == 0
          depth -= 1
        when '-'
          return true if depth == 0 && @text[i + 1]? == '>'
        when '|'
          return false if depth == 0
        end
        i += 1
      end
      false
    end

    # postfix := primary ('?' | '*' | '**' | '[' N ']' | '.class')*
    private def parse_postfix : TyId
      ty = parse_primary
      loop do
        skip_ws
        if accept_raw('?')
          ty = @table.nilable(ty)
        elsif peek_str("**")
          @pos += 2
          ty = @table.named?("Pointer", [@table.named?("Pointer", [ty]) || @table.unknown]) || @table.unknown
        elsif accept_raw('*')
          ty = @table.named?("Pointer", [ty]) || @table.unknown
        elsif peek == '['
          @pos += 1
          size_ty = parse_bracket_size
          ty = @table.named?("StaticArray", [ty, size_ty]) || @table.unknown
        elsif peek_str(".class")
          @pos += 6
          ty = @table.metaclass(ty)
        else
          break
        end
      end
      ty
    end

    private def parse_primary : TyId
      skip_ws
      c = peek
      if c == '('
        @pos += 1
        inner = parse_union
        expect(')')
        return inner
      end
      return parse_tuple if c == '{'
      if c == '_' && !ident_char?(@text[@pos + 1]?)
        @pos += 1
        return @table.unknown
      end
      if peek_typeof?
        return parse_typeof
      end
      if peek_str("self") && !ident_char?(@text[@pos + 4]?)
        @pos += 4
        return @self_type || @table.unknown
      end
      if c == '*' # splat in generic args: `Tuple(*T)`
        @pos += 1
        return parse_postfix
      end
      parse_path
    end

    # True when `typeof` followed by optional whitespace and `(` starts at `@pos`.
    private def peek_typeof? : Bool
      return false unless peek_str("typeof")
      i = @pos + 6
      return false if ident_char?(@text[i]?)
      while (c = @text[i]?) && c.whitespace?
        i += 1
      end
      @text[i]? == '('
    end

    # Resolves a `typeof(...)` type expression. Exact CST slice lookup runs
    # first so arbitrary Crystal literals, regexes, comments, or heredocs inside
    # `typeof(...)` do not need re-lexing; the balanced scan is a fallback for
    # standalone `TypeExprParser.parse` calls without a `typeofs` map.
    private def parse_typeof : TyId
      if m = @typeofs
        m.each do |slice, ty|
          if peek_str(slice)
            @pos += slice.size
            return ty
          end
        end
      end
      start = @pos
      @pos += 6
      skip_ws
      raise IndexError.new unless accept_raw('(')
      depth = 1
      while c = peek
        @pos += 1
        case c
        when '"'
          while ch = peek
            @pos += 1
            if ch == '\\'
              @pos += 1 if peek
            elsif ch == '"'
              break
            end
          end
        when '\''
          while ch = peek
            @pos += 1
            if ch == '\\'
              @pos += 1 if peek
            elsif ch == '\''
              break
            end
          end
        when '#'
          while (ch = peek) && ch != '\n'
            @pos += 1
          end
        when '(', '[', '{'
          depth += 1
        when ')', ']', '}'
          depth -= 1
          break if depth == 0
        end
      end
      (@typeofs.try { |m| m[@text[start...@pos]]? }) || @table.unknown
    end

    private def parse_tuple : TyId
      expect('{')
      skip_ws
      if accept('}')
        return @table.tuple([] of TyId)
      end
      # Named tuple if the first entry is `name:` (not `::`).
      named = named_key_ahead?(lowercase_only: true)
      names = [] of String
      elems = [] of TyId
      loop do
        skip_ws
        if named
          # A later entry without a `name:` (`{a: Int32, String}`) is not
          # a type: unknown, like any other parse error.
          names << read_named_key(lowercase_only: true)
        end
        elems << parse_union
        skip_ws
        break unless accept(',')
      end
      expect('}')
      velems = elems.map { |a| @table.virtualize(a) }
      named ? @table.named_tuple(names, velems) : @table.tuple(velems)
    end

    # A `key:` entry ahead in `NamedTuple(...)`'s arg list.
    private def named_entry_ahead? : Bool
      skip_ws
      named_key_ahead?(lowercase_only: false)
    end

    # Scans a named-tuple key starting at *pos*: `"..."` or an identifier
    # (lowercase/underscore start when `lowercase_only: true`, any word char
    # otherwise). Returns the char index immediately after the key, or nil.
    private def scan_named_key(pos : Int32, *, lowercase_only : Bool) : Int32?
      c = @text[pos]? || return nil
      if c == '"'
        i = pos + 1
        while (ch = @text[i]?) && ch != '"'
          i += 1
        end
        return ch == '"' ? i + 1 : nil
      end
      valid_start = lowercase_only ? (c.ascii_lowercase? || c == '_') : ident_char?(c)
      return nil unless valid_start
      i = pos + 1
      while ident_char?(@text[i]?)
        i += 1
      end
      i
    end

    # True when a `key:` entry (not `::`) begins at `@pos`.
    private def named_key_ahead?(*, lowercase_only : Bool) : Bool
      i = scan_named_key(@pos, lowercase_only: lowercase_only) || return false
      while (c = @text[i]?) && c.whitespace?
        i += 1
      end
      @text[i]? == ':' && @text[i + 1]? != ':'
    end

    # Consumes a `key:` entry at `@pos` and returns the unquoted key name.
    private def read_named_key(*, lowercase_only : Bool) : String
      start = @pos
      finish = scan_named_key(start, lowercase_only: lowercase_only) || raise IndexError.new
      @pos = finish
      expect(':')
      @text[start] == '"' ? @text[(start + 1)...(finish - 1)] : @text[start...finish]
    end

    # path := '::'? Const ('::' Const)* generic_args?
    private def parse_path : TyId
      start = @pos
      @pos += 2 if peek_str("::")
      loop do
        raise IndexError.new unless (c = peek) && c.uppercase?
        while ident_char?(@text[@pos]?)
          @pos += 1
        end
        break unless peek_str("::") && @text[@pos + 2]?.try(&.uppercase?)
        @pos += 2
      end
      path = @text[start...@pos]
      args = [] of TyId
      names = [] of String
      splatted = false
      parens = false
      if peek == '('
        parens = true
        @pos += 1
        skip_ws
        unless accept(')')
          if path.lchop("::") == "NamedTuple" && named_entry_ahead?
            # `a: T, "b c": U`
            loop do
              skip_ws
              # `%[k]: T` keys and keyless later entries: unknown.
              names << read_named_key(lowercase_only: false)
              args << parse_union
              skip_ws
              break unless accept(',')
            end
          else
            loop do
              skip_ws
              splatted ||= peek == '*'
              args << parse_generic_arg
              skip_ws
              break unless accept(',')
            end
          end
          expect(')')
        end
      end

      if !path.includes?("::") && (tp = @type_params[path]?)
        return tp
      end
      # `Tuple(A, B)` is the structural tuple `{A, B}` (args may be splats
      # or type params). During overload matching, fixed-width structural
      # patterns retain their elements and named keys even with free vars.
      # Splatted shapes remain nominal. `Tuple()` is the empty tuple;
      # bare `Tuple` is the generic class.
      if path.lchop("::") == "Tuple" && parens && !splatted &&
         (@structural_patterns || args.none? { |a| @table[a].kind.type_param? })
        return @table.tuple(args.map { |a| @table.virtualize(a) })
      end
      # `NamedTuple(a: A)` is the structural named tuple `{a: A}`, with
      # the same guards.
      if path.lchop("::") == "NamedTuple" && parens && !names.empty? && !splatted &&
         (@structural_patterns || args.none? { |a| @table[a].kind.type_param? })
        return @table.named_tuple(names, args.map { |a| @table.virtualize(a) })
      end
      # `Proc(A, R)` is the structural proc `A -> R` (`Proc(*T, R)` and
      # params stay nominal).
      if path.lchop("::") == "Proc" && !args.empty? && !splatted &&
         (@structural_patterns || args.none? { |a| @table[a].kind.type_param? })
        return @table.proc(args[0...-1], args.last)
      end
      # `Union(A, B)` is the union `A | B`; `Union(*T)` collapses to `T` so
      # stdlib `Tuple` signatures (`Array(Union(*T))`, `include Indexable(Union(*T))`)
      # substitute cleanly when `T` is bound to the tuple's element union.
      if path.lchop("::") == "Union" && parens && !args.empty?
        return @table.union(args)
      end
      # Built in, not declared in the stdlib.
      return @table.no_return if path.in?("NoReturn", "::NoReturn") && args.empty?
      def_id = @table.def_map.lookup_path(path, @ns, file: @file)
      # `Void` is built in too (a declared `Void` wins, as for any name).
      return @table.void if def_id.nil? && path.in?("Void", "::Void") && args.empty?
      def_id || return @table.unknown
      # lookup_path follows aliases to their target type, dropping generic
      # args (`alias IntP = Pointer(Int32)` → Pointer): parse the alias's
      # target text instead.
      if args.empty? && (raw = unresolved_alias(path)) && raw != def_id
        rinfo = @table.def_map[raw]
        if (rsite = rinfo.sites.first?) && (target = rsite.item.detail)
          return @table.alias_target(raw) { TypeExprParser.parse(target, @table, rinfo.namespace || Semantics::DefMap::PROGRAM, file: rsite.file) }
        end
      end
      info = @table.def_map[def_id]
      if info.kind.alias? && args.empty? && (site = info.sites.first?) && (target = site.item.detail)
        # `alias Stdio = Redirect | IO`: the aliased type (recursive aliases
        # stay nominal).
        return @table.alias_target(def_id) do
          TypeExprParser.parse(target, @table, info.namespace || Semantics::DefMap::PROGRAM, file: site.file)
        end
      end
      @table.named(def_id, args)
    end

    # The alias item *path* names (not followed), if it is one.
    private def unresolved_alias(path : String) : Semantics::TypeId?
      map = @table.def_map
      cur = map.lookup_path_raw(path, @ns, file: @file) || return nil
      map[cur].kind.alias? ? cur : nil
    end

    # Generic argument inside `Foo(...)`: integer literals (`4`, `0x10`,
    # `1_000`, `-1`), integer constants (`SIZE`, `M::LEN`), or a type union.
    private def parse_generic_arg : TyId
      skip_ws
      return parse_number if number_ahead?
      arg_start = @pos
      ty = parse_union
      slice = @text[arg_start...@pos].strip
      if !slice.empty? && !@type_params.has_key?(slice) && const_path?(slice)
        if @table.unknown?(ty) || @table.def_map.shadowing_constant_owner(slice, @ns, file: @file)
          if n = resolve_int_const(slice, @ns, @file)
            return @table.number(n)
          end
        end
      end
      ty
    end

    # Size argument inside `T[N]` shorthand (after `[` has been consumed).
    # Consumes through the matching `]` and resolves type params, integer
    # literals, or integer constants (falling back to Unknown on complex
    # expressions so `StaticArray(T, ?)` is preserved).
    private def parse_bracket_size : TyId
      start = @pos
      depth = 0
      close_pos = @text.size
      while c = peek
        if c == '(' || c == '[' || c == '{'
          depth += 1
          @pos += 1
        elsif c == ']' && depth == 0
          close_pos = @pos
          @pos += 1
          break
        elsif c == ')' || c == ']' || c == '}'
          depth -= 1 if depth > 0
          @pos += 1
        else
          @pos += 1
        end
      end
      slice = @text[start...close_pos].strip
      return @table.unknown if slice.empty?
      if !slice.includes?("::") && (tp = @type_params[slice]?)
        return tp
      end
      if n = eval_int_expr(slice, @ns, @file, 0)
        return @table.number(n)
      end
      @table.unknown
    end

    private def number_ahead? : Bool
      c = peek || return false
      c.ascii_number? || (c == '-' && !!@text[@pos + 1]?.try(&.ascii_number?))
    end

    private def parse_number : TyId
      start = @pos
      @pos += 1 if peek == '-'
      if peek == '0' && @text[@pos + 1]?.in?('x', 'X', 'b', 'B', 'o', 'O')
        @pos += 2
        while (c = peek) && (c.ascii_alphanumeric? || c == '_')
          @pos += 1
        end
      else
        while (c = peek) && (c.ascii_alphanumeric? || c == '_')
          @pos += 1
        end
      end
      n = TypeExprParser.parse_int_literal(@text[start...@pos])
      n ? @table.number(n) : @table.unknown
    end

    private def const_path?(text : String) : Bool
      i = text.starts_with?("::") ? 2 : 0
      return false if i >= text.size
      loop do
        c = text[i]? || return false
        return false unless c.ascii_uppercase?
        i += 1
        while (ch = text[i]?) && (ch.alphanumeric? || ch == '_')
          i += 1
        end
        break if i == text.size
        return false unless text[i, 2]? == "::"
        i += 2
      end
      true
    end

    private def resolve_int_const(path : String, ns : Semantics::TypeId, file : FileId?, depth : Int32 = 0) : Int64?
      return nil if depth > 8
      map = @table.def_map
      owner_path, sep, name = path.rpartition("::")
      owners = if sep.empty?
                 chain = [] of Semantics::TypeId
                 cur = ns.as(Semantics::TypeId?)
                 while c = cur
                   chain << c
                   cur = map[c].namespace
                 end
                 chain
               elsif owner_path.empty?
                 [Semantics::DefMap::PROGRAM]
               else
                 [map.lookup_path(owner_path, ns, file: file)].compact
               end
      owners.each do |o|
        const_file = sep.empty? && o == Semantics::DefMap::PROGRAM ? file : nil
        if found = map.lookup_constant_site(o, name, file: const_file, include_private: sep.empty?)
          decl_owner, site = found
          val = site.item.detail || return nil
          return eval_int_expr(val, decl_owner, site.file, depth + 1)
        end
      end
      nil
    end

    # Parses an integer literal with optional leading `-`/`+`, radix prefix
    # (`0x`/`0b`/`0o`), `_` separators, and Crystal integer type suffix.
    def self.parse_int_literal(raw : String) : Int64?
      s = raw.strip
      return nil if s.empty?
      neg = false
      if s.starts_with?('-')
        neg = true
        s = s[1..]
      elsif s.starts_with?('+')
        s = s[1..]
      end
      return nil if s.empty?
      # Strip optional Crystal integer suffix (`_i32`, `i32`, `_u8`, etc.).
      if m = s.match(/(?:_?[iu](?:8|16|32|64|128))\z/)
        s = s[0, m.begin]
      end
      return nil if s.empty?
      base = 10
      if s.starts_with?("0x") || s.starts_with?("0X")
        base = 16
        s = s[2..]
      elsif s.starts_with?("0b") || s.starts_with?("0B")
        base = 2
        s = s[2..]
      elsif s.starts_with?("0o") || s.starts_with?("0O")
        base = 8
        s = s[2..]
      end
      s = s.delete('_')
      return nil if s.empty?
      val = s.to_i64?(base) || return nil
      neg ? (val == Int64::MIN ? nil : -val) : val
    end

    # Evaluates simple compile-time integer constant expressions (`4`, `SIZE`,
    # `A * 2`, `1 << 8`, `(A + B) // 2`), mirroring Crystal's `MathInterpreter`.
    private def eval_int_expr(text : String, ns : Semantics::TypeId, file : FileId?, depth : Int32) : Int64?
      return nil if depth > 8
      trimmed = text.strip
      return nil if trimmed.empty?
      if n = TypeExprParser.parse_int_literal(trimmed)
        return n
      end
      if const_path?(trimmed)
        return resolve_int_const(trimmed, ns, file, depth)
      end
      IntExprEval.new(trimmed, self, ns, file, depth).eval
    end

    protected def eval_const_path_for_int(path : String, ns : Semantics::TypeId, file : FileId?, depth : Int32) : Int64?
      resolve_int_const(path, ns, file, depth)
    end

    private class IntExprEval
      @pos = 0
      @failed = false

      def initialize(@text : String, @owner : TypeExprParser, @ns : Semantics::TypeId, @file : FileId?, @depth : Int32)
      end

      def eval : Int64?
        val = parse_bit_or
        skip_ws
        return nil if @failed || @pos != @text.size
        val
      rescue OverflowError | DivisionByZeroError | ArgumentError
        nil
      end

      private def parse_bit_or : Int64
        v = parse_bit_and
        while !@failed
          skip_ws
          if accept_single('|')
            v |= parse_bit_and
          elsif accept_single('^')
            v ^= parse_bit_and
          else
            break
          end
        end
        v
      end

      private def parse_bit_and : Int64
        v = parse_shift
        while !@failed
          skip_ws
          if accept_single('&')
            v &= parse_shift
          else
            break
          end
        end
        v
      end

      private def parse_shift : Int64
        v = parse_add
        while !@failed
          skip_ws
          if accept_str("<<")
            r = parse_add
            return fail_val if r < 0 || r >= 64
            v = v << r
          elsif accept_str(">>")
            r = parse_add
            return fail_val if r < 0 || r >= 64
            v = v >> r
          else
            break
          end
        end
        v
      end

      private def parse_add : Int64
        v = parse_mul
        while !@failed
          skip_ws
          if accept_single('+')
            v = v + parse_mul
          elsif accept_single('-')
            v = v - parse_mul
          else
            break
          end
        end
        v
      end

      private def parse_mul : Int64
        v = parse_unary
        while !@failed
          skip_ws
          if accept_str("**")
            r = parse_unary
            return fail_val if r < 0 || r > 62
            v = v ** r
          elsif accept_single('*')
            v = v * parse_unary
          elsif accept_str("//")
            r = parse_unary
            return fail_val if r == 0
            v = v // r
          elsif accept_single('%')
            r = parse_unary
            return fail_val if r == 0
            v = v % r
          else
            break
          end
        end
        v
      end

      private def parse_unary : Int64
        skip_ws
        if accept_single('+')
          parse_unary
        elsif accept_single('-')
          -parse_unary
        elsif accept_single('~')
          ~parse_unary
        else
          parse_atom
        end
      end

      private def parse_atom : Int64
        skip_ws
        c = @text[@pos]? || return fail_val
        if c == '('
          @pos += 1
          v = parse_bit_or
          skip_ws
          return fail_val unless @text[@pos]? == ')'
          @pos += 1
          return v
        end
        if c.ascii_number?
          start = @pos
          if c == '0' && @text[@pos + 1]?.in?('x', 'X', 'b', 'B', 'o', 'O')
            @pos += 2
          end
          while (ch = @text[@pos]?) && (ch.ascii_alphanumeric? || ch == '_')
            @pos += 1
          end
          return TypeExprParser.parse_int_literal(@text[start...@pos]) || fail_val
        end
        if c.ascii_uppercase? || (c == ':' && @text[@pos + 1]? == ':')
          start = @pos
          @pos += 2 if @text[@pos, 2]? == "::"
          loop do
            ch = @text[@pos]? || return fail_val
            return fail_val unless ch.ascii_uppercase?
            @pos += 1
            while (k = @text[@pos]?) && (k.alphanumeric? || k == '_')
              @pos += 1
            end
            break unless @text[@pos, 2]? == "::"
            @pos += 2
          end
          return @owner.eval_const_path_for_int(@text[start...@pos], @ns, @file, @depth) || fail_val
        end
        fail_val
      end

      private def fail_val : Int64
        @failed = true
        0_i64
      end

      private def skip_ws : Nil
        while (c = @text[@pos]?) && c.whitespace?
          @pos += 1
        end
      end

      private def accept_str(s : String) : Bool
        return false unless @text[@pos, s.size]? == s
        @pos += s.size
        true
      end

      private def accept_single(c : Char) : Bool
        return false unless @text[@pos]? == c && @text[@pos + 1]? != c
        @pos += 1
        true
      end
    end

    private def ident_char?(c : Char?) : Bool
      !!c && (c.alphanumeric? || c == '_')
    end

    private def peek : Char?
      @text[@pos]?
    end

    private def peek_str(s : String) : Bool
      @text[@pos, s.size]? == s
    end

    private def skip_ws : Nil
      while (c = peek) && c.whitespace?
        @pos += 1
      end
    end

    private def accept(c : Char) : Bool
      skip_ws
      accept_raw(c)
    end

    private def accept_raw(c : Char) : Bool
      return false unless peek == c
      @pos += 1
      true
    end

    private def expect(c : Char) : Nil
      raise IndexError.new unless accept(c)
    end

    private def expect_str(s : String) : Nil
      skip_ws
      raise IndexError.new unless peek_str(s)
      @pos += s.size
    end
  end

  # Substitutes scoped TypeParams by TyId identity (capture-free).
  module Subst
    EMPTY = {} of TyId => TyId

    def self.apply(table : TypeTable, id : TyId, bindings : Hash(TyId, TyId)) : TyId
      return id if bindings.empty?
      t = table[id]
      return bindings[id]? || id if t.kind.type_param?
      return id if t.args.empty?
      rebuild(table, id, t.args.map { |a| apply(table, a, bindings) })
    end

    # Reconstruct a restriction after substituting its children. Matching
    # may substitute different occurrences of one variable differently.
    def self.rebuild(table : TypeTable, id : TyId, args : Array(TyId)) : TyId
      t = table[id]
      return id if args == t.args
      case t.kind
      when .named?       then table.named(t.def_id.not_nil!, args, virtual: t.virtual)
      when .metaclass?   then table.metaclass(args.first)
      when .tuple?       then table.tuple(args)
      when .named_tuple? then table.named_tuple(t.names, args)
      when .proc?        then table.proc(args[0...-1], args.last)
      when .union?       then table.union(args)
      else                    id
      end
    end

    # Any TypeParam left in *id*?
    def self.open?(table : TypeTable, id : TyId) : Bool
      t = table[id]
      t.kind.type_param? || t.args.any? { |a| open?(table, a) }
    end

    # Binds TypeParams in *pattern* against *actual* (structural, best
    # effort). `Array(T)` ~ `Array(String)` → T = String.
    def self.unify(table : TypeTable, pattern : TyId, actual : TyId, out bindings : Hash(TyId, TyId)) : Nil
      p = table[pattern]
      a = table[actual]
      case p.kind
      when .type_param?
        bindings[pattern] = bindings[pattern]?.try { |prev| table.union([prev, actual]) } || actual
      when .named?
        if a.kind.named? && a.def_id == p.def_id
          p.args.zip?(a.args) { |pp, aa| unify(table, pp, aa, bindings) if aa }
        elsif a.kind.tuple? && table.def_map[p.def_id.not_nil!].full_name == "Tuple"
          # `Tuple(K, V)` written as a generic ~ `{String, Int32}`.
          p.args.zip?(a.args) { |pp, aa| unify(table, pp, aa, bindings) if aa }
        end
      when .tuple?, .proc?
        if a.kind == p.kind
          p.args.zip?(a.args) { |pp, aa| unify(table, pp, aa, bindings) if aa }
        end
      when .named_tuple?
        if a.kind.named_tuple? && p.names.size == a.names.size
          p.names.each_with_index do |name, i|
            if j = a.names.index(name)
              unify(table, p.args[i], a.args[j], bindings)
            end
          end
        end
      when .metaclass?
        # `type : T.class` ~ `Float32` (the constant): T = Float32.
        unify(table, p.args[0], a.args[0], bindings) if a.kind.metaclass?
      when .union?
        # `T?` ~ `String?` or `T?` ~ `String`: bind T to the non-nil part.
        non_nil = p.args.reject { |m| table.nil_type?(m) }
        if non_nil.size == 1
          unify(table, non_nil[0], table.without_nil(actual), bindings)
        end
      end
    end
  end
end
