module Opal
  # Lightweight fiber-scoped phase duration accumulator for LSP request
  # profiling (`opal/perfStats` and `OPAL_SLOW_MS`).
  #
  # Tracks coarse phases (`def_map`, `lower`, `infer`) per active request
  # fiber without cross-contaminating interleaved `Job`s or background
  # warm-up. Nested calls into the same phase are guarded by a depth counter
  # so inner `ivar_type`/`constant_type` calls inside `Infer` are never
  # double-counted.
  module PhaseTimer
    class Phases
      getter def_map_ms = 0.0
      getter lower_ms = 0.0
      getter infer_ms = 0.0
      @def_map_depth = 0
      @lower_depth = 0
      @infer_depth = 0

      def measure_def_map(&)
        @def_map_depth += 1
        t = @def_map_depth == 1 ? Time.instant : nil
        begin
          yield
        ensure
          @def_map_depth -= 1
          @def_map_ms += t.elapsed.total_milliseconds if t
        end
      end

      def measure_lower(&)
        @lower_depth += 1
        t = @lower_depth == 1 ? Time.instant : nil
        begin
          yield
        ensure
          @lower_depth -= 1
          @lower_ms += t.elapsed.total_milliseconds if t
        end
      end

      def measure_infer(&)
        @infer_depth += 1
        t = @infer_depth == 1 ? Time.instant : nil
        begin
          yield
        ensure
          @infer_depth -= 1
          @infer_ms += t.elapsed.total_milliseconds if t
        end
      end
    end

    @@active = {} of UInt64 => Phases

    def self.current? : Phases?
      return nil if @@active.empty?
      @@active[Fiber.current.object_id]?
    end

    # Runs the block with *phases* attached to the current fiber.
    def self.track(phases : Phases = Phases.new, &)
      fid = Fiber.current.object_id
      prev = @@active[fid]?
      @@active[fid] = phases
      begin
        yield phases
      ensure
        prev ? (@@active[fid] = prev) : @@active.delete(fid)
      end
    end

    def self.measure_def_map(&)
      if p = current?
        p.measure_def_map { yield }
      else
        yield
      end
    end

    def self.measure_lower(&)
      if p = current?
        p.measure_lower { yield }
      else
        yield
      end
    end

    def self.measure_infer(&)
      if p = current?
        p.measure_infer { yield }
      else
        yield
      end
    end
  end
end
