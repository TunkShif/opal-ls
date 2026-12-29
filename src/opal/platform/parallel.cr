module Opal::Platform
  # Target-aware parallel work-queue execution.
  #
  # Native multithreaded builds run workers on `Fiber::ExecutionContext::Parallel`.
  # Single-threaded targets (`wasm32`, `-Dwithout_mt`, or `-Dpreview_mt` without
  # execution contexts) compile without referencing `Fiber::ExecutionContext`
  # and execute sequentially on the calling fiber.
  module Parallel
    private struct WorkerError
      getter exception : Exception

      def initialize(@exception : Exception)
      end
    end

    def self.supported? : Bool
      {% if flag?(:wasm32) || flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        false
      {% else %}
        true
      {% end %}
    end

    def self.default_workers : Int32
      {% if flag?(:wasm32) || flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        1
      {% else %}
        (System.cpu_count.to_i // 2).clamp(1, 8)
      {% end %}
    end

    # Runs a dynamic work queue over *Item* values producing *Result* values,
    # with per-worker state managed by *acquire* / *release*.
    #
    # *next_item* and the block (receiving each *Result*) always run on the
    # calling fiber, so the block may enqueue new items for *next_item* and
    # may `yield` to its own caller.
    #
    # *acquire*, *work*, and *release* run on worker fibers (one isolated
    # `State` per worker) when `workers > 1` and `#supported?`, or inline on
    # the calling fiber otherwise. All workers finish and run *release* before
    # `.work_queue` returns.
    def self.work_queue(
      name : String,
      workers : Int32,
      next_item : -> Item?,
      acquire : -> State,
      release : State -> Nil,
      work : (State, Item) -> Result,
      *,
      capacity : Int32 = 4096,
      & : Result ->
    ) : Nil forall State, Item, Result
      {% if flag?(:wasm32) || flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        run_sequential(next_item, acquire, release, work) { |result| yield result }
      {% else %}
        if workers <= 1
          run_sequential(next_item, acquire, release, work) { |result| yield result }
          return
        end
        run_parallel(name, workers, capacity, next_item, acquire, release, work) { |result| yield result }
      {% end %}
    end

    # Stateless dynamic work queue (no per-worker resource lifecycle).
    def self.work_queue(
      name : String,
      workers : Int32,
      next_item : -> Item?,
      work : Item -> Result,
      *,
      capacity : Int32 = 4096,
      & : Result ->
    ) : Nil forall Item, Result
      work_queue(
        name,
        workers,
        next_item: next_item,
        acquire: -> { nil },
        release: ->(_state : Nil) { nil },
        work: ->(_state : Nil, item : Item) { work.call(item) },
        capacity: capacity,
      ) { |result| yield result }
    end

    private def self.run_sequential(
      next_item : -> Item?,
      acquire : -> State,
      release : State -> Nil,
      work : (State, Item) -> Result,
      & : Result ->
    ) : Nil forall State, Item, Result
      state = acquire.call
      begin
        while item = next_item.call
          yield work.call(state, item)
        end
      ensure
        release.call(state)
      end
    end

    {% unless flag?(:wasm32) || flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def self.run_parallel(
        name : String,
        workers : Int32,
        capacity : Int32,
        next_item : -> Item?,
        acquire : -> State,
        release : State -> Nil,
        work : (State, Item) -> Result,
        & : Result ->
      ) : Nil forall State, Item, Result
        # Every send happens with fewer than `cap` items in flight, so neither
        # channel's buffer is ever full: no send blocks.
        cap = Math.max(capacity, 1)
        queue = Channel(Item).new(cap)
        results = Channel(Result | WorkerError).new(cap)
        done = Channel(Nil).new(workers)
        ctx = Fiber::ExecutionContext::Parallel.new(name, workers)
        workers.times { spawn_worker(ctx, queue, results, done, acquire, release, work) }
        in_flight = 0
        begin
          loop do
            while in_flight < cap && (item = next_item.call)
              queue.send(item)
              in_flight += 1
            end
            break if in_flight == 0
            received = results.receive
            in_flight -= 1
            if received.is_a?(WorkerError)
              raise received.exception
            else
              yield received
            end
          end
        ensure
          queue.close
          workers.times { done.receive }
        end
      end

      # Kept in a separate method on purpose: Crystal closures capture
      # *method-level* variables, so invoking `spawn_worker` per worker ensures
      # each spawned fiber gets an isolated `state` instance (never shared
      # across threads).
      private def self.spawn_worker(
        ctx : Fiber::ExecutionContext::Parallel,
        queue : Channel(Item),
        results : Channel(Result | WorkerError),
        done : Channel(Nil),
        acquire : -> State,
        release : State -> Nil,
        work : (State, Item) -> Result,
      ) : Nil forall State, Item, Result
        ctx.spawn do
          begin
            state = acquire.call
            begin
              while item = queue.receive?
                begin
                  results.send(work.call(state, item))
                rescue ex
                  results.send(WorkerError.new(ex))
                end
              end
            ensure
              release.call(state)
            end
          rescue ex
            # `acquire` failed before consuming items: report so caller does
            # not deadlock if other workers drain.
            results.send(WorkerError.new(ex))
          ensure
            done.send(nil)
          end
        end
      end
    {% end %}
  end
end
