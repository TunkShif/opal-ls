require "../spec_helper"
require "../support/prelude"

include Opal

# CPA & solver soundness baseline fixtures and observability specs (Refs #89, #110).
# Each regression fixture below reproduces a verified gap against Crystal 1.22.3
# semantics (`crystal eval` + `compiler/crystal/semantic/`) together with control
# cases that must remain invariant across Track B1-B4.

private def cpa_setup(src : String, uri : String = "file:///cpa.cr")
  parser = Syntax::Parser.new
  map = Semantics::DefMap.new(Set(String).new)
  map.add_file(FileId.new(0_u32), Items::Lower.lower(parser.parse(PRELUDE)))
  vfs = VFS.new
  id = vfs.id_for(uri)
  map.add_file(id, Items::Lower.lower(parser.parse(src)))
  typing = Types::Engine.new(map, vfs)
  state = vfs.open(uri, src, 1_i64)
  {typing, state, vfs}
end

private def cpa_def_locals(typing : Types::Engine, state : FileState, marker : String) : Hash(String, String)
  bodies = Types::Bodies.new(state)
  off = state.text.byte_index(marker).not_nil!.to_u32
  body, inf = typing.infer_at(state, bodies, off).not_nil!
  result = {} of String => String
  body.bindings.each do |b|
    next unless b.kind.local? || b.kind.block_arg?
    result[b.name] = typing.table.to_s(inf.binding_type(b.id))
  end
  result
end

private def cpa_call_resolution(typing : Types::Engine, state : FileState, marker : String, call_name : String) : Types::CallResolution
  bodies = Types::Bodies.new(state)
  off = state.text.byte_index(marker).not_nil!.to_u32
  body, inf = typing.infer_at(state, bodies, off).not_nil!
  call = body.exprs.find! { |e| e.kind.call? && e.name == call_name }
  inf.resolutions[call.id]
end

describe "CPA inference baseline and solver observability" do
  describe "narrowed union overloads and unrestricted controls" do
    it "reproduces union restriction narrowing gaps while preserving Crystal unrestricted controls" do
      src = <<-CR
        class Base
        end

        class SubA < Base
        end

        class Box(T)
          getter value : T

          def initialize(@value : T)
          end
        end

        def pick(x : Base)
          x
        end

        def pick(x : String)
          x.size
        end

        def numeric(x : Int)
          x
        end

        def numeric(x : String)
          x.size
        end

        def broad(x : Int32 | Float64)
          x
        end

        def broad(x : String)
          x.size
        end

        def as_block(x : Int)
          yield x
        end

        def as_block(x : String)
          yield x
        end

        def unbox(x : Box(T)) forall T
          x.value
        end

        def unbox(x : Int32)
          x
        end

        def wrap(x)
          [x]
        end

        def fallback(x : Int32)
          x
        end

        def fallback(x)
          [x]
        end

        def entry(u_is : Int32 | String, u_sub : SubA | String, u_box : Box(String) | Int32)
          r_pick = pick(u_sub)
          r_numeric = numeric(u_is)
          r_broad = broad(u_is)
          r_as_block = as_block(u_is) { |v| v }
          r_unbox = unbox(u_box)
          r_wrap = wrap(u_is)
          r_fallback = fallback(u_is)
          {r_pick, r_numeric, r_broad, r_as_block, r_unbox, r_wrap, r_fallback}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "r_pick = pick")

      # Controls (must stay exact Crystal semantics across all Track B phases):
      # Crystal passes the entire union to unrestricted params & unrestricted fallbacks.
      got["r_wrap"].should eq "Array(Int32 | String)"
      got["r_fallback"].should eq "Int32 | Array(Int32 | String)"

      # Track B2: per-overload MatchedCall restriction narrowing feeds body specialization,
      # block signatures/yield summaries, and forall bindings.
      got["r_pick"].should eq "Int32 | SubA"
      got["r_numeric"].should eq "Int32"
      got["r_broad"].should eq "Int32"
      got["v"].should eq "Int32 | String"
      got["r_as_block"].should eq "Int32 | String"
      got["r_unbox"].should eq "Int32 | String"
    end
  end

  describe "depth-cut query-order poisoning" do
    it "does not poison cached summaries or InferResults when a deep chain hits MAX_DEPTH" do
      defs = (0..11).map do |i|
        "def link#{i}\n  link#{i + 1}\nend"
      end.join("\n\n")
      src = <<-CR
        #{defs}

        def link12
          42
        end

        def deep_entry
          d = link0
          d
        end

        def shallow_entry
          s = link11
          s
        end
        CR

      # Order 1: query deep_entry first (hits MAX_DEPTH = 12), then shallow_entry, then deep_entry again.
      typing_deep_first, state1, _ = cpa_setup(src)
      bodies1 = Types::Bodies.new(state1)
      deep_off = src.byte_index("d = link0").not_nil!.to_u32
      shallow_off = src.byte_index("s = link11").not_nil!.to_u32

      deep_body, deep_inf = typing_deep_first.infer_at(state1, bodies1, deep_off).not_nil!
      deep_inf.complete?.should be_false
      deep_inf.completion_status.reason.should eq Types::IncompleteReason::DepthBudget
      typing_deep_first.summaries.depth_cuts.should be > 0
      typing_deep_first.summaries.uncached.should be > 0
      typing_deep_first.summaries.size.should eq 0
      typing_deep_first.memory_stats[:results_total].should eq 0
      deep_b = deep_body.bindings.find! { |b| b.name == "d" }
      typing_deep_first.table.to_s(deep_inf.binding_type(deep_b.id)).should eq "?"

      # Repeating the same depth-0 query before any dependency commits reuses the
      # non-authoritative incomplete memo in O(1) without re-exploring the chain,
      # while still reporting Incomplete and leaving @cache / @results clean.
      computed_before = typing_deep_first.summaries.computed
      _, deep_repeat = typing_deep_first.infer_at(state1, bodies1, deep_off).not_nil!
      deep_repeat.complete?.should be_false
      deep_repeat.completion_status.reason.should eq Types::IncompleteReason::DepthBudget
      typing_deep_first.summaries.computed.should eq computed_before
      typing_deep_first.summaries.size.should eq 0
      typing_deep_first.memory_stats[:results_total].should eq 0

      # Shallow query is NOT poisoned by the earlier depth cut (depth 0 < memo depth 11)
      # and transitively evicts link0..link10 from the incomplete memo upon commit.
      shallow_body, shallow_inf = typing_deep_first.infer_at(state1, bodies1, shallow_off).not_nil!
      shallow_inf.complete?.should be_true
      shallow_b = shallow_body.bindings.find! { |b| b.name == "s" }
      typing_deep_first.table.to_s(shallow_inf.binding_type(shallow_b.id)).should eq "Int32"

      # Re-querying deep_entry succeeds cleanly because tainted results were not cached.
      _, deep_retry = typing_deep_first.infer_at(state1, bodies1, deep_off).not_nil!
      deep_retry.complete?.should be_true
      typing_deep_first.table.to_s(deep_retry.binding_type(deep_b.id)).should eq "Int32"

      # Order 2 (fresh engine): querying shallow_entry first resolves both cleanly.
      typing_shallow_first, state2, _ = cpa_setup(src)
      shallow_fresh = cpa_def_locals(typing_shallow_first, state2, "s = link11")
      deep_after_shallow = cpa_def_locals(typing_shallow_first, state2, "d = link0")
      shallow_fresh["s"].should eq "Int32"
      deep_after_shallow["d"].should eq "Int32"
      typing_shallow_first.summaries.depth_cuts.should eq 0
    end
  end

  describe "unconverged recursive SCC handling" do
    it "converges an 8-def ring via dirty worklist and never commits false NoReturn when capped" do
      src = <<-CR
        def ring0(n : Int32)
          ring1(n - 1) if n > 0
          ring7(n - 1)
        end

        def ring1(n : Int32)
          ring2(n - 1) if n > 0
          ring0(n - 1)
        end

        def ring2(n : Int32)
          ring3(n - 1) if n > 0
          ring1(n - 1)
        end

        def ring3(n : Int32)
          ring4(n - 1) if n > 0
          ring2(n - 1)
        end

        def ring4(n : Int32)
          ring5(n - 1) if n > 0
          ring3(n - 1)
        end

        def ring5(n : Int32)
          ring6(n - 1) if n > 0
          ring4(n - 1)
        end

        def ring6(n : Int32)
          ring7(n - 1) if n > 0
          ring5(n - 1)
        end

        def ring7(n : Int32)
          n <= 0 ? 1 : ring6(n - 1)
        end

        def ring_entry
          a = ring0(1)
          b = ring5(1)
          c = ring6(1)
          {a, b, c}
        end
        CR

      # Default budget: dirty worklist + reverse edges converges all 8 ring members to Int32.
      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = ring0")

      got["a"].should eq "Int32"
      got["b"].should eq "Int32"
      got["c"].should eq "Int32"
      typing.summaries.scc_exits_converged.should be >= 1
      typing.summaries.scc_exits_iter_capped.should eq 0
      typing.summaries.uncached.should eq 0

      # Artificially capped SCC budget (max_scc_iters: 0): unconverged members must NEVER
      # commit to cache or fabricate false NoReturn.
      parser = Syntax::Parser.new
      map = Semantics::DefMap.new(Set(String).new)
      map.add_file(FileId.new(0_u32), Items::Lower.lower(parser.parse(PRELUDE)))
      vfs = VFS.new
      uri = "file:///ring_cap.cr"
      id = vfs.id_for(uri)
      map.add_file(id, Items::Lower.lower(parser.parse(src)))
      cap_state = vfs.open(uri, src, 1_i64)
      bodies = Types::Bodies.new(cap_state)
      off = src.byte_index("a = ring0").not_nil!.to_u32
      body = bodies.at(off).not_nil!

      table = Types::TypeTable.new(map)
      sums = Types::Summaries.new(table, max_scc_iters: 0)
      ctx = Types::DefContext.new(Semantics::DefMap::PROGRAM, table.unknown, [] of String)
      _, _, status = sums.open_scope do
        inf = Types::Infer.new(body, ctx, table)
        inf.summaries = sums
        inf.source_loader = ->(s : Semantics::Site) { cap_state.tree.node_at(s.item.range.start, s.item.range.end) }
        inf.with_tree(cap_state.tree).run
        b_binding = body.bindings.find! { |x| x.name == "b" }
        c_binding = body.bindings.find! { |x| x.name == "c" }
        # Unconverged ring5/ring6 sanitize Pending to Unknown (never false NoReturn)
        # and are memoized only within the active scope without committing to @cache.
        table.to_s(inf.binding_type(b_binding.id)).should eq "?"
        table.to_s(inf.binding_type(c_binding.id)).should eq "?"
      end
      status.incomplete?.should be_true
      status.reason.should eq Types::IncompleteReason::SccIterCap
      sums.scc_exits_iter_capped.should be > 0
      sums.uncached.should be > 0
      sums.size.should eq 0
    end

    it "never turns provisional Pending into NoReturn for pure recursion cycles" do
      src = <<-CR
        def spin(n : Int32)
          spin(n - 1)
        end

        def entry(flag : Bool)
          a = spin(1)
          b = flag ? 1 : spin(1)
          {a, b}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = spin")
      got["a"].should eq "?"
      # Committed Pending is sanitized to Unknown so it never vanishes from a caller's union.
      got["b"].should eq "?"
    end
  end

  describe "structural type-nesting depth cap and live budget scope" do
    it "caps nested container types so polymorphic recursion becomes an immediate SCC cycle" do
      src = <<-CR
        def wrap(x, n : Int32)
          n <= 0 ? x : wrap([x], n - 1)
        end

        def entry
          r = wrap(1, 5)
          r
        end
        CR

      typing, state, _ = cpa_setup(src)
      bodies = Types::Bodies.new(state)
      off = src.byte_index("r = wrap").not_nil!.to_u32
      body, inf = typing.infer_at(state, bodies, off).not_nil!
      b = body.bindings.find! { |x| x.name == "r" }
      ty = inf.binding_type(b.id)

      # Depth cap triggers an SCC cycle well below MAX_DEPTH with zero depth cuts.
      typing.summaries.depth_cuts.should eq 0
      typing.summaries.scc_exits_converged.should be >= 1
      inf.complete?.should be_true
      typing.table.depth_of(ty).should be <= Types::TypeTable::MAX_TYPE_DEPTH
      # Outer container structure (Array) is preserved.
      typing.table.to_s(ty).should contain("Array(")
    end

    it "preserves Pending vs NoReturn union laws and bounds Tuple/NamedTuple/Proc nesting" do
      parser = Syntax::Parser.new
      map = Semantics::DefMap.new(Set(String).new)
      map.add_file(FileId.new(0_u32), Items::Lower.lower(parser.parse(PRELUDE)))
      table = Types::TypeTable.new(map)
      int32 = table.named!("Int32")

      # Pending never collapses to NoReturn.
      table.union([table.pending]).should eq table.pending
      table.union([table.pending, table.no_return]).should eq table.pending
      table.union(table.pending, table.no_return).should eq table.pending
      table.union(table.no_return, table.pending).should eq table.pending
      table.union([table.no_return]).should eq table.no_return
      table.union([table.pending, int32]).should eq int32
      table.union(table.pending, int32).should eq int32

      # Tuple, NamedTuple, Proc depth cap preserves outer container and caps depth.
      tup = int32
      nt = int32
      pr = int32
      10.times do
        tup = table.tuple([tup])
        nt = table.named_tuple(["v"], [nt])
        pr = table.proc([int32], pr)
      end
      table.depth_of(tup).should eq Types::TypeTable::MAX_TYPE_DEPTH
      table.depth_of(nt).should eq Types::TypeTable::MAX_TYPE_DEPTH
      table.depth_of(pr).should eq Types::TypeTable::MAX_TYPE_DEPTH
      table[tup].kind.should eq Types::TyKind::Tuple
      table[nt].kind.should eq Types::TyKind::NamedTuple
      table[pr].kind.should eq Types::TyKind::Proc
      table.to_s(tup).should start_with("Tuple(Tuple(")
      table.to_s(tup).should contain("?")
    end

    it "gives infer_at_live an explicit budget scope matching infer_body" do
      defs = (0..11).map do |i|
        "def d#{i}\n  d#{i + 1}\nend"
      end.join("\n\n")
      src = <<-CR
        #{defs}

        def d12
          1
        end

        def live_entry
          x = d0
          x
        end
        CR

      typing, state, _ = cpa_setup(src)
      bodies = Types::Bodies.new(state)
      off = src.byte_index("x = d0").not_nil!.to_u32
      _, live = typing.infer_at_live(state, bodies, off).not_nil!
      live.completion_status.incomplete?.should be_true
      live.completion_status.reason.should eq Types::IncompleteReason::DepthBudget
      typing.summaries.size.should eq 0
      typing.call_facts(state, bodies, off)
      typing.memory_stats[:call_facts_bodies].should eq 0
      typing.mark_call_facts_complete(state.id, state.revision, expected_bodies: 1)
      typing.each_complete_call_fact(state.id, ["d0"]) { |_| }.should be_false
      body = bodies.at(off).not_nil!
      typing.remember_call_search(state, ["d0"], [{body.range, body.method_body?}])
      typing.each_searched_call_fact(state.id, ["d0"]) { |_| fail "partial body was reused" }.should be_false
    end

    it "prunes provably disjoint is_a? branches while keeping downcasts, modules, and reordered NamedTuples" do
      src = <<-CR
        module Marker
        end

        class Base
        end

        class Sub < Base
        end

        def dead_float(x : Int32)
          if x.is_a?(Float32 | Float64)
            return unknown_call_that_does_not_exist(x)
          end
          x
        end

        def downcast(x : Base)
          if x.is_a?(Sub)
            return x
          end
          nil
        end

        def module_check(x : Base)
          if x.is_a?(Marker)
            return x
          end
          nil
        end

        def named_tuple_check(x : NamedTuple(a: Int32, b: String))
          if x.is_a?(NamedTuple(b: String, a: Int32))
            return x
          end
          nil
        end

        def named_tuple_disjoint(x : NamedTuple(a: Int32))
          if x.is_a?(NamedTuple(b: Int32))
            return unknown_call_that_does_not_exist(x)
          end
          x
        end

        def tuple_arity_mismatch(x : Tuple(Int32, String))
          if x.is_a?(Tuple(Int32))
            return unknown_call_that_does_not_exist(x)
          end
          x
        end

        def entry(b : Base, nt : NamedTuple(a: Int32, b: String), nt2 : NamedTuple(a: Int32), tup : Tuple(Int32, String))
          r1 = dead_float(1)
          r2 = downcast(b)
          r3 = module_check(b)
          r4 = named_tuple_check(nt)
          r5 = tuple_arity_mismatch(tup)
          r6 = named_tuple_disjoint(nt2)
          {r1, r2, r3, r4, r5, r6}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "r1 = dead_float")
      got["r1"].should eq "Int32"
      got["r2"].should eq "Sub?"
      got["r3"].should eq "Marker?"
      got["r4"].should contain("a: Int32")
      got["r4"].should contain("b: String")
      got["r5"].should eq "Tuple(Int32, String)"
      got["r6"].should eq "NamedTuple(a: Int32)"
    end
  end

  describe "irrelevant unrestricted arguments and MAX_COMBOS" do
    it "only splits dispatch-relevant positions so irrelevant unrestricted union args do not truncate" do
      src = <<-CR
        def dispatch5(tag : Int32, a, b, c, d)
          yield tag
        end

        def dispatch5(tag : String, a, b, c, d)
          yield tag
        end

        def entry(u : Int32 | String)
          res = dispatch5(u, u, u, u, u) { |v| v }
          res
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "res = dispatch5")
      res = cpa_call_resolution(typing, state, "res = dispatch5", "dispatch5")

      typing.summaries.combo_truncations.should eq 0
      res.kind.should eq Types::ResolutionKind::MultipleRuntimeTargets
      res.coverage.should eq Types::Coverage::Complete
      res.uncertainty.should eq Types::UncertaintyReason::None
      got["v"].should eq "Int32 | String"
      got["res"].should eq "Int32 | String"
    end

    it "conservatively joins block parameter rows when genuine restricted combinations truncate at MAX_COMBOS" do
      src = <<-CR
        def heavy(a : Int32, b : Int32 | String, c : Int32 | String, d : Int32 | String, e : Int32 | String)
          yield 1
        end

        def heavy(a : String, b : Int32 | String, c : Int32 | String, d : Int32 | String, e : Int32 | String)
          yield "s"
        end

        def entry(u : Int32 | String)
          res = heavy(u, u, u, u, u) { |v| v }
          res
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "res = heavy")
      res = cpa_call_resolution(typing, state, "res = heavy", "heavy")

      typing.summaries.combo_truncations.should be > 0
      res.kind.should eq Types::ResolutionKind::Ambiguous
      res.coverage.should eq Types::Coverage::Unknown
      res.uncertainty.should eq Types::UncertaintyReason::ComboTruncation
      got["v"].should eq "Int32 | String"
      got["res"].should eq "Int32 | String"
    end
  end

  describe "partial union coverage classification" do
    it "preserves navigation targets while reporting Coverage::Partial and avoiding proven return types" do
      src = <<-CR
        class HasFoo
          def foo : Int32
            1
          end
        end

        class NoFoo
        end

        def only_int(x : Int32) : Int32
          x
        end

        def entry(u : Int32 | String, r : HasFoo | NoFoo)
          a = only_int(u)
          b = r.foo
          {a, b}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = only_int")
      arg_res = cpa_call_resolution(typing, state, "a = only_int", "only_int")
      recv_res = cpa_call_resolution(typing, state, "a = only_int", "foo")

      arg_res.candidates.size.should eq 1
      arg_res.kind.should eq Types::ResolutionKind::Unique
      arg_res.coverage.should eq Types::Coverage::Partial
      arg_res.complete?.should be_false
      got["a"].should eq "?"

      recv_res.candidates.size.should eq 1
      recv_res.kind.should eq Types::ResolutionKind::Unique
      recv_res.coverage.should eq Types::Coverage::Partial
      recv_res.complete?.should be_false
      got["b"].should eq "?"
    end
  end

  describe "tightened CallResolver matching, global ::call, and declaration completeness" do
    it "matches union-vs-union, generic ancestors, NamedTuple, Proc, autocast targets, and splat restrictions" do
      src = <<-CR
        module Seq(T)
        end

        class IntList
          include Seq(Int32)
        end

        class StrList
          include Seq(String)
        end

        def uv(x : Int32 | Float64)
          :num
        end

        def uv(x : String)
          :str
        end

        def seq_pick(xs : Seq(Int))
          1
        end

        def seq_pick(xs : Seq(String))
          "s"
        end

        def nt_pick(x : NamedTuple(b: String, a: Int))
          x[:a]
        end

        def nt_pick(x : NamedTuple(a: String, b: Int))
          x[:a]
        end

        def nt_unify(x : NamedTuple(b: U, a: T)) forall T, U
          {x[:a], x[:b]}
        end

        def proc_pick(f : Int32 -> String)
          1
        end

        def proc_pick(f : Int32 -> Int32)
          "i"
        end

        def proc_void(f : Int32 -> )
          1
        end

        def u_cast(x : Int64 | String)
          x
        end

        def sp_int(*xs : Int)
          xs
        end

        def sp_int(*xs)
          xs
        end

        def entry(
          u_nf : Int32 | Float64,
          il : IntList,
          sl : StrList,
          nt1 : NamedTuple(a: Int32, b: String),
          nt2 : NamedTuple(a: String, b: Int32),
          f_str : Proc(Int32, String),
          f_int : Proc(Int32, Int32),
          f_nr : Proc(Int32, NoReturn),
          u_is : Int32 | String
        )
          r_uv = uv(u_nf)
          r_seq_i = seq_pick(il)
          r_seq_s = seq_pick(sl)
          r_nt1 = nt_pick(nt1)
          r_nt2 = nt_pick(nt2)
          r_ntu = nt_unify(nt1)
          r_p1 = proc_pick(f_str)
          r_p2 = proc_pick(f_int)
          r_pnr = proc_pick(f_nr)
          r_pv = proc_void(f_str)
          r_cast = u_cast(1)
          r_sp = sp_int(u_is, 2_i64)
          {r_uv, r_seq_i, r_seq_s, r_nt1, r_nt2, r_ntu, r_p1, r_p2, r_pnr, r_pv, r_cast, r_sp}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "r_uv = uv")

      got["r_uv"].should eq "Symbol"
      got["r_seq_i"].should eq "Int32"
      got["r_seq_s"].should eq "String"
      got["r_nt1"].should eq "Int32"
      got["r_nt2"].should eq "String"
      got["r_ntu"].should eq "Tuple(Int32, String)"
      got["r_p1"].should eq "Int32"
      got["r_p2"].should eq "String"
      # NoReturn proc matches both overloads -> union of returns.
      got["r_pnr"].should eq "Int32 | String"
      got["r_pv"].should eq "Int32"
      got["r_cast"].should eq "Int64"
      got["r_sp"].should eq "Tuple(Int32 | String, Int64)"
    end

    it "does not merge incompatible generic module instantiations in unions" do
      src = <<-CR
        module Boxable(T)
        end

        class PairBox(K, V)
          include Boxable(Tuple(K, V))
        end

        class StrBox
          include Boxable(String)
        end

        def accept(x : PairBox(String, Int32) | Boxable(String)) : Bool
          true
        end

        def entry(p : PairBox(String, Int32), s : StrBox)
          a = accept(p)
          b = accept(s)
          {a, b}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = accept")
      got["a"].should eq "Bool"
      got["b"].should eq "Bool"
    end

    it "resolves top-level ::call syntax to PROGRAM instead of self" do
      src = <<-CR
        def boom(msg : String) : NoReturn
          raise msg
        end

        class MyLexer
          def boom(msg)
            ::boom(msg)
          end

          def run(x : Int32?)
            v = x || boom("missing")
            v
          end
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "v = x || boom")
      got["v"].should eq "Int32"
    end

    it "propagates DefMap declaration incompleteness into DispatchResult coverage" do
      src = <<-CR
        macro failing_macro
          {% raise "boom" %}
        end

        class IncompleteType
          failing_macro
          def ok : Int32
            1
          end
        end

        class CompleteType
          def ok : Int32
            1
          end
        end

        def entry(inc : IncompleteType, ok : CompleteType)
          a = inc.missing_generated
          b = inc.ok
          c = ok.missing_real
          d = ok.ok
          {a, b, c, d}
        end
        CR

      parser = Syntax::Parser.new
      vfs = VFS.new
      prelude_id = vfs.id_for("file:///prelude.cr")
      app_uri = "file:///inc_app.cr"
      app_id = vfs.id_for(app_uri)
      prelude_tree = Items::Lower.lower(parser.parse(PRELUDE))
      app_tree = Items::Lower.lower(parser.parse(src))
      trees = {prelude_id => prelude_tree, app_id => app_tree}
      texts = {prelude_id => PRELUDE, app_id => src}
      paths = {prelude_id => "/prelude.cr", app_id => "/inc_app.cr"}

      builder = Semantics::DefMapBuilder.new(
        Set(String).new,
        ->(fid : FileId) { trees[fid]? },
        ->(fid : FileId) { paths[fid]? },
        ->(fid : FileId) { texts[fid]? },
        ->(_p : String, _f : String) { [] of FileId },
      )
      map = builder.build([prelude_id, app_id])
      inc_id = map.lookup_path("::IncompleteType").not_nil!
      ok_id = map.lookup_path("::CompleteType").not_nil!
      map.declarations_incomplete?(inc_id).should be_true
      map.declarations_incomplete?(ok_id).should be_false

      typing = Types::Engine.new(map, vfs)
      state = vfs.open(app_uri, src, 1_i64)
      res_inc_missing = cpa_call_resolution(typing, state, "a = inc.missing_generated", "missing_generated")
      res_inc_ok = cpa_call_resolution(typing, state, "a = inc.missing_generated", "ok")
      res_ok_missing = cpa_call_resolution(typing, state, "a = inc.missing_generated", "missing_real")

      res_inc_missing.coverage.should eq Types::Coverage::Unknown
      res_inc_missing.uncertainty.should eq Types::UncertaintyReason::IncompleteDeclarations
      res_inc_ok.coverage.should eq Types::Coverage::Unknown
      res_inc_ok.uncertainty.should eq Types::UncertaintyReason::IncompleteDeclarations
      res_ok_missing.coverage.should eq Types::Coverage::Partial
      res_ok_missing.uncertainty.should eq Types::UncertaintyReason::None
    end
  end

  describe "MAX_SHAPES per-parameter widening and canonical summary keys" do
    it "preserves omitted defaults and monomorphic parameters past MAX_SHAPES" do
      classes = (1..18).map { |i| "class T#{i}; end" }.join("\n")
      calls = (1..18).map { |i| "r#{i} = defaulted(T#{i}.new)" }.join("\n  ")
      pair_calls = (1..18).map { |i| "p#{i} = keep_second(T#{i}.new, \"const\")" }.join("\n  ")
      src = <<-CR
        #{classes}

        def defaulted(x, y = "hi")
          y
        end

        def keep_second(x, y)
          {x, y}
        end

        def entry
          #{calls}
          #{pair_calls}
          {r18, p18}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "r1 = defaulted")

      got["r1"].should eq "String"
      got["r16"].should eq "String"
      got["r17"].should eq "String"
      got["r18"].should eq "String"
      got["p1"].should eq "Tuple(T1, String)"
      got["p17"].should eq "Tuple(?, String)"
      got["p18"].should eq "Tuple(?, String)"
      typing.summaries.shape_fallbacks.should be > 0
      typing.summaries.max_shape_bucket_size.should be <= Types::Summaries::MAX_SHAPES
    end

    it "bounds block and yield specializations past MAX_SHAPES without false Nil" do
      classes = (1..24).map { |i| "class K#{i}; end" }.join("\n")
      calls = (1..24).map { |i| "r#{i} = with_blk(K#{i}.new) { |v| K#{i}.new }" }.join("\n  ")
      cond_calls = (1..24).map { |i| "m#{i} = maybe_blk(K#{i}.new) { |v| K#{i}.new }" }.join("\n  ")
      src = <<-CR
        #{classes}

        def with_blk(x)
          yield x
        end

        def maybe_blk(x)
          if x
            yield x
          end
        end

        def entry
          #{calls}
          #{cond_calls}
          {r24, m24}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "r1 = with_blk")

      typing.summaries.shape_fallbacks.should be > 0
      typing.summaries.max_shape_bucket_size.should be <= Types::Summaries::MAX_SHAPES
      # Widened block_ret stays Unknown (never nil/Pending), so `if x; yield x; end`
      # degrades to "?" rather than falsely collapsing to "Nil".
      got["m24"].should eq "?"
    end

    it "bounds distinct omitted masks with a block even when the fallback bucket fills" do
      typing, _, _ = cpa_setup("def f(a = 1, b = 2, c = 3); yield; end")
      site = typing.def_map[Semantics::DefMap::PROGRAM].members["f"].first
      table = typing.table
      cache = Types::Summaries.new(table, max_shapes: 1)
      int = table.named?("Int32").not_nil!
      8.times do |mask|
        omitted = (0..2).select { |i| mask.bit(i) == 1 }
        cache.get(site, int, [int, int, int, int], omitted: omitted, has_block_slot: true) do |args, defaults|
          (defaults || [] of Int32).should eq omitted
          args.last.should eq int
          Types::Summaries::Summary.new(int, [] of Types::TyId)
        end
      end
      cache.size.should eq 1 + Types::Summaries::MAX_FALLBACK_SHAPES
      cache.invalidate_file(site.file)
      cache.size.should eq 0
      cache.max_shape_bucket_size.should eq 0
    end

    it "strips unused block_ret for statement-only yielders and omits redundant t == rt args" do
      src = <<-CR
        def stmt_tap(x : Int32)
          yield x
          x
        end

        def loop_each(n : Int32)
          i = 0
          while i < n
            yield i
            i += 1
          end
          n
        end

        def value_map(x : Int32)
          yield x
        end

        def exact_param(x : Int32)
          x + 1
        end

        def entry(u : Int32)
          a = stmt_tap(1) { "str" }
          b = stmt_tap(2) { true }
          c = stmt_tap(3) { 1.5 }
          d = loop_each(5) { |i| "s" }
          e = loop_each(5) { |i| true }
          f = value_map(1) { "mapped" }
          g = value_map(1) { true }
          h = exact_param(u)
          {a, b, c, d, e, f, g, h}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = stmt_tap")
      got["a"].should eq "Int32"
      got["b"].should eq "Int32"
      got["c"].should eq "Int32"
      got["d"].should eq "Int32"
      got["e"].should eq "Int32"
      got["f"].should eq "String"
      got["g"].should eq "Bool"
      got["h"].should eq "Int32"
      # stmt_tap (3 different block return types) and loop_each (2 different block
      # return types) each share a single canonical summary (block_ret stripped +
      # redundant `Int32 == Int32` omitted), while value_map keeps 2 distinct shapes.
      typing.summaries.size.should be <= 6
    end

    it "retains the seed of a feedback loop while the block result is unresolved" do
      src = <<-CR
        def step(memo, run : Bool)
          while run
            memo = yield memo
            run = false
          end
          memo
        end

        def entry(run : Bool, input)
          a = step(1, run) { |acc| input }
          b = step(1, run) { |other| "s" }
          {a, b}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = step")
      got["acc"].should eq "Int32"
      got["b"].should eq "Int32 | String"
    end

    it "distinguishes assigned block values even after an earlier discarded yield" do
      src = <<-CR
        def assigned
          yield
          x = yield
          {x, true}
        end

        def entry
          a = assigned { "x" }
          b = assigned { 2 }
          {a, b}
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = assigned")
      got["a"].should eq "Tuple(String, Bool)"
      got["b"].should eq "Tuple(Int32, Bool)"
    end

    it "does not spend fallback slots on depth cuts" do
      typing, _, _ = cpa_setup("def f(a = 1, b = 2, c = 3); yield; end")
      site = typing.def_map[Semantics::DefMap::PROGRAM].members["f"].first
      table = typing.table
      cache = Types::Summaries.new(table, max_depth: 1, max_shapes: 1)
      int = table.named?("Int32").not_nil!
      args = [int, int, int, int]
      value = Types::Summaries::Summary.new(int, [] of Types::TyId)
      cache.get(site, int, args, has_block_slot: true) { value }
      cache.expansion(1_u64, 0, int, [] of Types::TyId) do
        (1..4).each do |mask|
          omitted = (0..2).select { |i| mask.bit(i) == 1 }
          cache.get(site, int, args, omitted: omitted, has_block_slot: true) { value }
        end
        value
      end
      cache.depth_cuts.should eq 4
      cache.get(site, int, args, omitted: [0, 2], has_block_slot: true) { value }.returns.should eq int
    end

    it "invalidates cached yield_info when a def edits from statement-only yield to returning yield" do
      # Same byte length (`yield x; x` vs `  yield x `) so DefMap ranges stay valid.
      src = <<-CR
        def helper(x : Int32)
          yield x; x
        end

        def entry
          r = helper(1) { "hello" }
          r
        end
        CR

      typing, state, vfs = cpa_setup(src, uri: "file:///yield_inv.cr")
      cpa_def_locals(typing, state, "r = helper")["r"].should eq "Int32"

      edited_src = src.sub("yield x; x", "  yield x ")
      edited = vfs.change("file:///yield_inv.cr", 2_i64, [{nil.as(LineCol?), nil.as(LineCol?), edited_src}], PositionEncoding::UTF16)
      typing.evict_file(edited.id, keep_revision: edited.revision)
      typing.invalidate_summaries(edited.id)

      cpa_def_locals(typing, edited, "r = helper")["r"].should eq "String"
    end
  end

  describe "solver observability counters" do
    it "tracks completed vs provisional hits, converged SCC exits, and Engine#memory_stats" do
      src = <<-CR
        def ping(n : Int32)
          return 0 if n <= 0
          pong(n - 1)
        end

        def pong(n : Int32)
          return "ok" if n <= 0
          ping(n - 1)
        end

        def caller_a
          x = ping(2)
          x
        end

        def caller_b
          y = pong(2)
          y
        end
        CR

      typing, state, _ = cpa_setup(src)
      cpa_def_locals(typing, state, "x = ping")["x"].should eq "Int32 | String"
      cpa_def_locals(typing, state, "y = pong")["y"].should eq "Int32 | String"

      s = typing.summaries
      s.provisional_hits.should be > 0
      s.completed_hits.should be > 0
      s.cut_hits.should eq s.provisional_hits
      s.hits.should eq(s.completed_hits + s.provisional_hits)
      s.scc_exits_converged.should be >= 1
      s.scc_exits_iter_capped.should eq 0
      s.depth_cuts.should eq 0
      s.total_cuts.should eq 0

      stats = typing.memory_stats[:solver_stats]
      stats[:completed_hits].should eq s.completed_hits
      stats[:provisional_hits].should eq s.provisional_hits
      stats[:scc_exits_converged].should eq s.scc_exits_converged
      stats[:combo_truncations].should eq s.combo_truncations
    end

    it "tracks total_cuts, scc_exits_budget_capped, and scc_exits_size_capped with bounded budgets" do
      src = <<-CR
        def a(n : Int32)
          n <= 0 ? 1 : b(n - 1)
        end

        def b(n : Int32)
          n <= 0 ? "x" : c(n - 1)
        end

        def c(n : Int32)
          a(n - 1)
        end

        def entry
          r = a(1)
          r
        end
        CR

      parser = Syntax::Parser.new
      map = Semantics::DefMap.new(Set(String).new)
      map.add_file(FileId.new(0_u32), Items::Lower.lower(parser.parse(PRELUDE)))
      vfs = VFS.new
      uri = "file:///budget.cr"
      id = vfs.id_for(uri)
      tree = parser.parse(src)
      map.add_file(id, Items::Lower.lower(tree))
      state = vfs.open(uri, src, 1_i64)
      bodies = Types::Bodies.new(state)
      off = src.byte_index("r = a").not_nil!.to_u32
      body = bodies.at(off).not_nil!

      # Tiny total budget triggers total_cuts.
      table1 = Types::TypeTable.new(map)
      sums1 = Types::Summaries.new(table1, max_total: 2)
      ctx1 = Types::DefContext.new(Semantics::DefMap::PROGRAM, table1.unknown, [] of String)
      inf1 = Types::Infer.new(body, ctx1, table1)
      inf1.summaries = sums1
      inf1.source_loader = ->(s : Semantics::Site) { state.tree.node_at(s.item.range.start, s.item.range.end) }
      inf1.with_tree(state.tree).run
      sums1.total_cuts.should be > 0

      # Tiny SCC size cap triggers scc_exits_size_capped on a 3-node SCC.
      table2 = Types::TypeTable.new(map)
      sums2 = Types::Summaries.new(table2, max_scc_size: 2)
      ctx2 = Types::DefContext.new(Semantics::DefMap::PROGRAM, table2.unknown, [] of String)
      inf2 = Types::Infer.new(body, ctx2, table2)
      inf2.summaries = sums2
      inf2.source_loader = ->(s : Semantics::Site) { state.tree.node_at(s.item.range.start, s.item.range.end) }
      inf2.with_tree(state.tree).run
      sums2.scc_exits_size_capped.should be >= 1
      sums2.size.should eq 0
      sums2.uncached.should be > 0
    end
  end
end

describe "shared generic restrictions" do
  it "checks earlier bindings before ranking positional, named, nested and variadic overloads" do
    src = <<-CR
      def same(x : T, y : T) forall T; 1; end
      def same(x, y); "fallback"; end
      def nested(x : Array(T), y : T) forall T; 1; end
      def nested(x, y); "fallback"; end
      def within(x : Tuple(T, T)) forall T; 1; end
      def within(x); "fallback"; end
      def many(*xs : T) forall T; 1; end
      def many(*xs); "fallback"; end
      def pair(*xs : *Tuple(T, T)) forall T; 1; end
      def pair(*xs); "fallback"; end
      def options(**xs : T) forall T; 1; end
      def options(**xs); "fallback"; end
      def fields(**xs : **NamedTuple(x: T, y: T)) forall T; 1; end
      def fields(**xs); "fallback"; end
      def yielding(x : T, y : T, & : -> Int32) forall T; 1; end
      def yielding(x, y, &); "fallback"; end
      class Holder(T)
        def self.pick(x : T, y : T); 1; end
        def self.pick(x, y); "fallback"; end
      end
      def entry
        conflict = same(1, "s")
        equal = same(1, 2)
        named = same(y: "s", x: 1)
        array = nested([1], "s")
        good_array = nested([1], 2)
        tuple = within({1, "s"})
        splat = many(1, "s")
        packed = pair(1, "s")
        options_call = options(x: 1, y: "s")
        fields_call = fields(x: 1, y: "s")
        good_fields = fields(x: 1, y: 2)
        block_call = yielding(1, "s") { 1 }
        owner = Holder.pick(1, "s")
        bound = Holder(Int32).pick(1, "s")
      end
      CR
    typing, state, _ = cpa_setup(src)
    locals = cpa_def_locals(typing, state, "conflict =")
    locals.should eq({"conflict" => "String", "equal" => "Int32", "named" => "String",
                      "array" => "String", "good_array" => "Int32", "tuple" => "String", "splat" => "String",
                      "options_call" => "String", "fields_call" => "String", "good_fields" => "Int32",
                      "packed" => "String", "block_call" => "String", "owner" => "String", "bound" => "String"})
    dispatch = cpa_call_resolution(typing, state, "conflict =", "same")
    dispatch.complete?.should be_true
    dispatch.matches.size.should eq 1
    dispatch.matches.first.site.item.name_range.start.should eq src.byte_index("same(x, y)").not_nil!
  end

  it "binds a leading union as a whole and narrows later occurrences per overload" do
    src = <<-CR
      def same(x : T, y : T) forall T; y; end
      def same(x, y); false; end
      def only(x : T, y : T) forall T; 1; end
      def entry(u : Int32 | String)
        first = same(u, 1)
        second = same(1, u)
        both = same(u, u)
        bad = only(1, "s")
      end
      CR
    typing, state, _ = cpa_setup(src)
    locals = cpa_def_locals(typing, state, "first =")
    locals["first"].should eq "Int32"
    locals["second"].should eq "Int32 | Bool"
    locals["both"].should eq "Int32 | String"
    dispatch = cpa_call_resolution(typing, state, "first =", "only")
    dispatch.kind.name_only?.should be_true
    dispatch.partial?.should be_true
  end
  it "respects positional expansion, named-only order and nullable restrictions" do
    src = <<-CR
      def ordinary(z : T, a : T) forall T; 1; end
      def ordinary(z, a); false; end
      def keyword(*, z : T, a : T) forall T; 1; end
      def keyword(*, z, a); false; end
      def nullable(x : T?, y : T) forall T; 1; end
      def nullable(x, y); false; end
      def only(x : T, y : T) forall T; 1; end
      def entry(u : Int32 | String, v : Int32?)
        ordered = ordinary(a: u, z: 1)
        supplied = keyword(a: u, z: 1)
        conflict = nullable(1, "s")
        matched = nullable(v, 1)
        rejected = nullable(v, nil)
        uncovered = only(1, u)
      end
      CR
    typing, state, _ = cpa_setup(src)
    locals = cpa_def_locals(typing, state, "ordered =")
    locals["ordered"].should eq "Int32 | Bool"
    locals["supplied"].should eq "Int32"
    locals["conflict"].should eq "Bool"
    locals["matched"].should eq "Int32"
    locals["rejected"].should eq "Bool"
    dispatch = cpa_call_resolution(typing, state, "ordered =", "only")
    dispatch.matches.size.should eq 1
    dispatch.partial?.should be_true
  end

  it "isolates competing bindings and preserves uncertainty for an unknown first argument" do
    src = <<-CR
      def pick(x : T, y : T, z) forall T; 1; end
      def pick(x, y : T, z : T) forall T; true; end
      def pick(x, y, z); "fallback"; end
      def same(x : T, y : T) forall T; 1; end
      def same(x, y); false; end
      def entry(missing)
        right = pick(1, "s", "s")
        left = pick(1, 1, "s")
        neither = pick(1, "s", 1)
        uncertain = same(missing, "s")
      end
      CR
    typing, state, _ = cpa_setup(src)
    locals = cpa_def_locals(typing, state, "right =")
    locals["right"].should eq "Bool"
    locals["left"].should eq "Int32"
    locals["neither"].should eq "String"
    dispatch = cpa_call_resolution(typing, state, "right =", "same")
    dispatch.complete?.should be_false
    dispatch.matches.size.should eq 2
  end
end
