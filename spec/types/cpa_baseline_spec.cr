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

      # Baseline Track B2 gaps (currently CallCandidate retains un-narrowed arg_types):
      # Target (Track B2): "Int32 | SubA"
      got["r_pick"].should eq "Int32 | Base"
      # Target (Track B2): "Int32"
      got["r_numeric"].should eq "Int32 | Int"
      # Target (Track B2): "Int32"
      got["r_broad"].should eq "Int32 | Float64"
      # Target (Track B2): "Int32 | String" (block param v narrowed per overload)
      got["v"].should eq "String | Int"
      got["r_as_block"].should eq "String | Int"
      # Target (Track B2): "String | Int32"
      got["r_unbox"].should eq "?"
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
    it "reproduces combo truncation and first-row silent block-param drop on 5 union args" do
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

      # Baseline Track B2 bug: 2^5 = 32 > MAX_COMBOS(16) truncates even though args a..d
      # are unrestricted in every overload, marking Ambiguous and dropping String in |v|.
      # Target (Track B2): combo_truncations == 0, MultipleRuntimeTargets, v == "Int32 | String".
      typing.summaries.combo_truncations.should be > 0
      res.kind.should eq Types::ResolutionKind::Ambiguous
      got["v"].should eq "Int32"
    end
  end

  describe "partial union coverage classification" do
    it "reproduces partial argument-union and receiver-union coverage misclassified as Unique" do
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
      arg_res = cpa_call_resolution(typing, state, "a = only_int", "only_int")
      recv_res = cpa_call_resolution(typing, state, "a = only_int", "foo")

      # Baseline Track B2 bug: single surviving candidate is classified Unique despite
      # uncovered union member (String for only_int, NoFoo for r.foo).
      # Target (Track B2): keep navigation target candidate while reporting Coverage::Partial.
      arg_res.candidates.size.should eq 1
      arg_res.kind.should eq Types::ResolutionKind::Unique
      recv_res.candidates.size.should eq 1
      recv_res.kind.should eq Types::ResolutionKind::Unique
    end
  end

  describe "MAX_SHAPES fallback behavior" do
    it "reproduces lost omitted defaults past MAX_SHAPES" do
      classes = (1..18).map { |i| "class T#{i}; end" }.join("\n")
      calls = (1..18).map { |i| "r#{i} = defaulted(T#{i}.new)" }.join("\n  ")
      src = <<-CR
        #{classes}

        def defaulted(x, y = "hi")
          y
        end

        def entry
          #{calls}
          r18
        end
        CR

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "r1 = defaulted")

      got["r1"].should eq "String"
      got["r16"].should eq "String"
      typing.summaries.shape_fallbacks.should be > 0
      # Baseline Track B3 bug: fallback_omitted is nil when there is no block,
      # so call 17 drops omitted default `y = "hi"` and degrades to "?".
      # Target (Track B3): got["r17"] == "String" and got["r18"] == "String".
      got["r17"].should eq "?"
      got["r18"].should eq "?"
    end

    it "reproduces unbounded block and for_yields fallback buckets past MAX_SHAPES" do
      classes = (1..24).map { |i| "class K#{i}; end" }.join("\n")
      calls = (1..24).map { |i| "r#{i} = with_blk(K#{i}.new) { |v| K#{i}.new }" }.join("\n  ")
      src = <<-CR
        #{classes}

        def with_blk(x)
          yield x
        end

        def entry
          #{calls}
          r24
        end
        CR

      typing, state, _ = cpa_setup(src)
      cpa_def_locals(typing, state, "r1 = with_blk")

      typing.summaries.shape_fallbacks.should be > 0
      # Baseline Track B3 bug: fallback keys still vary per arg/block_ret and keep
      # inserting into @shapes[shape_key], growing past MAX_SHAPES (16).
      # Target (Track B3): max_shape_bucket_size stays strictly bounded.
      typing.summaries.max_shape_bucket_size.should be > Types::Summaries::MAX_SHAPES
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
