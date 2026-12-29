require "../spec_helper"

private class IsolatedWorkerState
  getter id : Int32
  @busy = Atomic(Int32).new(0)

  def initialize(@id : Int32)
  end

  def process(value : Int32) : Int32
    raise "worker state #{@id} used concurrently" if @busy.swap(1) != 0
    begin
      value * 10
    ensure
      @busy.set(0)
    end
  end
end

describe Opal::Platform do
  it "provides a valid fallback target triple" do
    triple = Opal::Platform.default_triple
    Opal::Workspace::Project.lib_c_target(triple).should_not be_nil
    Opal::Items.flags_for_triple(triple).should_not be_empty
  end

  it "exposes memory stats and trim through both Platform::Memory and Opal::Memory" do
    Opal::Platform::Memory.trim
    Opal::Memory.trim

    os = Opal::Platform::Memory.os_stats
    os[:platform].should_not be_empty

    libc = Opal::Platform::Memory.libc_stats
    libc[:allocator].should_not be_empty

    gc = Opal::Platform::Memory.gc_stats
    gc[:heap_size].should be > 0
    gc[:live_bytes].should be >= 0
    Opal::Memory.gc_stats[:heap_size].should be > 0
  end

  it "keeps reference objects alive through Platform.keep_alive and Syntax.keep_alive" do
    obj = Opal::Syntax::Parser.parse("def f; 1; end\n")
    begin
      Opal::Platform.keep_alive(obj)
      Opal::Syntax.keep_alive(obj)
      obj.root.has_error?.should be_false
    ensure
      obj.dispose
    end
  end

  describe Opal::Platform::Parallel do
    it "reports sensible default worker counts" do
      workers = Opal::Platform::Parallel.default_workers
      if Opal::Platform::Parallel.supported?
        workers.should be >= 1
        workers.should be <= 8
      else
        workers.should eq 1
      end
    end

    it "processes dynamic work queues identically in sequential and parallel modes" do
      [1, 4].each do |worker_count|
        # Seed with roots 1..8; each single-digit item dynamically enqueues item + 100.
        todo = (1..8).to_a
        results = [] of Int32
        acquired = Atomic(Int32).new(0)
        released = Atomic(Int32).new(0)

        Opal::Platform::Parallel.work_queue(
          "platform-spec",
          worker_count,
          next_item: -> { todo.shift? },
          acquire: -> { IsolatedWorkerState.new(acquired.add(1)) },
          release: ->(_state : IsolatedWorkerState) { released.add(1); nil },
          work: ->(state : IsolatedWorkerState, item : Int32) { state.process(item) },
          capacity: 4,
        ) do |res|
          results << res
          raw = res // 10
          todo << (raw + 100) if raw < 100
        end

        expected = ((1..8).to_a + (101..108).to_a).map { |x| x * 10 }.sort
        results.sort.should eq expected
        released.get.should eq acquired.get
        acquired.get.should eq(Opal::Platform::Parallel.supported? ? worker_count : 1)
      end
    end

    it "supports the stateless work_queue overload" do
      [1, 3].each do |worker_count|
        todo = [2, 4, 6, 8]
        out_vals = [] of Int32
        Opal::Platform::Parallel.work_queue(
          "platform-stateless",
          worker_count,
          next_item: -> { todo.shift? },
          work: ->(x : Int32) { x + 1 },
        ) do |v|
          out_vals << v
        end
        out_vals.sort.should eq [3, 5, 7, 9]
      end
    end

    it "releases worker state cleanly when the result handler raises" do
      [1, 3].each do |worker_count|
        todo = (1..10).to_a
        acquired = Atomic(Int32).new(0)
        released = Atomic(Int32).new(0)

        expect_raises(Exception, "stop early") do
          Opal::Platform::Parallel.work_queue(
            "platform-abort",
            worker_count,
            next_item: -> { todo.shift? },
            acquire: -> { IsolatedWorkerState.new(acquired.add(1)) },
            release: ->(_state : IsolatedWorkerState) { released.add(1); nil },
            work: ->(state : IsolatedWorkerState, item : Int32) { state.process(item) },
            capacity: 2,
          ) do |_res|
            raise "stop early"
          end
        end

        released.get.should eq acquired.get
      end
    end
  end
end
