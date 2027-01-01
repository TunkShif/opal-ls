require "../types/infer"
require "../runtime/phase_timer"

module Opal::LSP
  # Lightweight per-method latency tracker and `opal/perfStats` handler.
  #
  # Always collects bounded duration samples (last `MAX_SAMPLES` per method),
  # coarse phase totals (`def_map`, `lower`, `infer`, `other`), and a bounded
  # ring of slow requests. Setting `OPAL_SLOW_MS=<ms>` also logs a warning
  # with the phase breakdown whenever a request exceeds that threshold.
  class Server
    MAX_SLOW_REQUESTS    =    32
    DEFAULT_SLOW_RING_MS = 100.0

    record SlowRequestEvent,
      method : String,
      total_ms : Float64,
      def_map_ms : Float64,
      lower_ms : Float64,
      infer_ms : Float64,
      other_ms : Float64,
      timestamp_ms : Int64

    private class MethodTiming
      MAX_SAMPLES = 512

      getter count = 0_i64
      getter total_ms = 0.0
      getter max_ms = 0.0
      getter def_map_ms = 0.0
      getter lower_ms = 0.0
      getter infer_ms = 0.0
      getter other_ms = 0.0
      @samples = Array(Float64).new
      @cursor = 0

      def record(ms : Float64, def_map_ms : Float64, lower_ms : Float64, infer_ms : Float64, other_ms : Float64) : Nil
        @count += 1
        @total_ms += ms
        @max_ms = ms if ms > @max_ms
        @def_map_ms += def_map_ms
        @lower_ms += lower_ms
        @infer_ms += infer_ms
        @other_ms += other_ms
        if @samples.size < MAX_SAMPLES
          @samples << ms
        else
          @samples[@cursor] = ms
          @cursor = (@cursor + 1) % MAX_SAMPLES
        end
      end

      def to_stats
        sorted = @samples.sort
        {
          count:    @count,
          total_ms: @total_ms.round(2),
          p50_ms:   percentile(sorted, 50.0).round(2),
          p95_ms:   percentile(sorted, 95.0).round(2),
          p99_ms:   percentile(sorted, 99.0).round(2),
          max_ms:   @max_ms.round(2),
          phases:   {
            def_map_ms: @def_map_ms.round(2),
            lower_ms:   @lower_ms.round(2),
            infer_ms:   @infer_ms.round(2),
            other_ms:   @other_ms.round(2),
          },
        }
      end

      private def percentile(sorted : Array(Float64), p : Float64) : Float64
        return 0.0 if sorted.empty?
        idx = ((p / 100.0) * (sorted.size - 1)).round.to_i.clamp(0, sorted.size - 1)
        sorted[idx]
      end
    end

    @perf_timings = {} of String => MethodTiming
    @slow_threshold_ms : Float64? = ENV["OPAL_SLOW_MS"]?.try(&.to_f?)
    property slow_ring_threshold_ms : Float64 = ENV["OPAL_SLOW_MS"]?.try(&.to_f?) || DEFAULT_SLOW_RING_MS
    @slow_requests = Deque(SlowRequestEvent).new(MAX_SLOW_REQUESTS)

    private def record_request_timing(method : String, elapsed : Time::Span, phases : PhaseTimer::Phases? = nil) : Nil
      return if method == "opal/memoryStats" || method == "opal/perfStats"
      ms = elapsed.total_milliseconds
      def_map_ms = phases ? phases.def_map_ms : 0.0
      lower_ms = phases ? phases.lower_ms : 0.0
      infer_ms = phases ? phases.infer_ms : 0.0
      other_ms = Math.max(0.0, ms - def_map_ms - lower_ms - infer_ms)

      (@perf_timings[method] ||= MethodTiming.new).record(ms, def_map_ms, lower_ms, infer_ms, other_ms)
      if ms >= @slow_ring_threshold_ms
        @slow_requests.shift if @slow_requests.size >= MAX_SLOW_REQUESTS
        @slow_requests << SlowRequestEvent.new(
          method: method,
          total_ms: ms.round(2),
          def_map_ms: def_map_ms.round(2),
          lower_ms: lower_ms.round(2),
          infer_ms: infer_ms.round(2),
          other_ms: other_ms.round(2),
          timestamp_ms: Time.utc.to_unix_ms,
        )
      end
      if (thresh = @slow_threshold_ms) && ms >= thresh
        Log.warn do
          "slow request #{method}: #{ms.round(1)}ms " \
          "(def_map=#{def_map_ms.round(1)}ms, lower=#{lower_ms.round(1)}ms, infer=#{infer_ms.round(1)}ms, other=#{other_ms.round(1)}ms)"
        end
      end
    end

    private def perf_stats(params : JSON::Any)
      reset = params.as_h?.try(&.["reset"]?.try(&.as_bool?)) || false
      methods = {} of String => NamedTuple(
        count: Int64,
        total_ms: Float64,
        p50_ms: Float64,
        p95_ms: Float64,
        p99_ms: Float64,
        max_ms: Float64,
        phases: NamedTuple(
          def_map_ms: Float64,
          lower_ms: Float64,
          infer_ms: Float64,
          other_ms: Float64,
        ),
      )
      @perf_timings.keys.sort!.each do |m|
        methods[m] = @perf_timings[m].to_stats
      end
      slow_requests = @slow_requests.map do |ev|
        {
          method:       ev.method,
          total_ms:     ev.total_ms,
          def_map_ms:   ev.def_map_ms,
          lower_ms:     ev.lower_ms,
          infer_ms:     ev.infer_ms,
          other_ms:     ev.other_ms,
          timestamp_ms: ev.timestamp_ms,
        }
      end.to_a
      index_stats = indexes.map do |idx|
        s = idx.def_map_stats
        recent = idx.recent_invalidations.map do |ev|
          {
            file:         ev.file,
            reason:       ev.reason.snake_name,
            detail:       ev.detail,
            has_error:    ev.has_error,
            timestamp_ms: ev.timestamp_ms,
          }
        end
        {
          root:                     idx.project.root,
          rebuilds:                 idx.rebuilds,
          expansions:               s.expansions,
          expansion_bytes:          s.expansion_bytes,
          failed_expansions:        s.failed,
          output_capped_expansions: s.output_capped_expansions,
          capped:                   s.capped?,
          hooks_capped:             s.hooks_capped?,
          bytes_capped:             s.bytes_capped?,
          timed_out:                s.timed_out?,
          root_capped:              s.root_capped?,
          expansion_cache_hits:     idx.expansion_cache.hits,
          expansion_cache_miss:     idx.expansion_cache.misses,
          expansion_cache_disk:     idx.expansion_cache.persistent_hits,
          update_reasons:           idx.update_reason_counts,
          recent_invalidations:     recent,
        }
      end
      result = {
        methods:                  methods,
        slow_requests:            slow_requests,
        capturing_names_rebuilds: Types::Infer.capturing_names_rebuilds,
        indexes:                  index_stats,
        warmup:                   warmup_perf_stats,
        diagnostics:              {aborted_slices: @diagnostic_aborts, stalled_slices: @diagnostic_stalls},
        typing:                   typing_churn_stats,
      }
      if reset
        @perf_timings.clear
        @slow_requests.clear
        indexes.each(&.reset_perf_telemetry)
        @diagnostic_aborts = @diagnostic_stalls = 0_i64
        reset_warmup_perf_telemetry
        reset_typing_perf_telemetry
      end
      result
    end
  end
end
