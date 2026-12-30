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
    it "reproduces cached Unknown poisoning when querying a deep chain before a shallow entry" do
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

      # Order 1: query deep_entry first (hits MAX_DEPTH = 12), then shallow_entry.
      typing_deep_first, state1, _ = cpa_setup(src)
      deep_res = cpa_def_locals(typing_deep_first, state1, "d = link0")
      shallow_after_deep = cpa_def_locals(typing_deep_first, state1, "s = link11")

      typing_deep_first.summaries.depth_cuts.should be > 0
      deep_res["d"].should eq "?"
      # Baseline Track B1 bug: link11 was committed as Unknown during link0's depth cut.
      # Target (Track B1): shallow_after_deep["s"] == "Int32" and uncached > 0.
      shallow_after_deep["s"].should eq "?"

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
    it "reproduces committed false NoReturn on an 8-def ring exceeding MAX_SCC_ITERS" do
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

      typing, state, _ = cpa_setup(src)
      got = cpa_def_locals(typing, state, "a = ring0")

      got["a"].should eq "Int32"
      typing.summaries.scc_exits_iter_capped.should be > 0
      # Baseline Track B1 bug: unconverged ring5/ring6 are committed as NoReturn.
      # Target (Track B1): never NoReturn (converge to "Int32" with worklist/reverse edges,
      # or stay "?" without committing if budget-capped).
      got["b"].should eq "NoReturn"
      got["c"].should eq "NoReturn"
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
      sums2.scc_exits_size_capped.should eq 1
    end
  end
end
