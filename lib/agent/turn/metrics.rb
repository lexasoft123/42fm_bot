module Agent
  class Turn
    private

    def reset_turn_metrics
      @turn_metrics_active = true
      @turn_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @turn_iterations = 0
      @turn_llm_calls = 0
      @turn_tool_calls = 0
      @turn_corrections = 0
      @turn_status = 'unknown'
      @last_turn_metrics = nil
    end

    def classify_turn_status(result)
      if %w[generate_image generate_video].include?(@last_action_tool) && @last_action_payload&.fetch(:status, nil) == 'queued'
        return 'queued'
      end
      return 'silence' if result.to_s.empty?
      return 'fallback' if result == SAFE_FAILURE_REPLY
      return 'reference_unavailable' if result.to_s.include?(IMAGE_REFERENCE_MISSING)
      return 'dependency_unavailable' if @pending_prerequisites.any? || result.to_s.include?(ReadDependencies::UNAVAILABLE)
      return 'image_mode_error' if result == IMAGE_MODE_ERROR || @image_failure_notice == IMAGE_MODE_ERROR
      return 'action_failed' if @last_action_payload&.fetch(:status, nil) == 'failed' || (result == @historical_edit_error && @historical_edit_error)
      return 'unknown_status' if result == UNKNOWN_STATUS_REPLY
      return 'search_unverified' if result.to_s.start_with?('Не удалось найти подходящие текстовые источники')
      return 'route_rejected' if @route_rejected && !trusted_simple_acknowledgement
      'ok'
    end

    def trace_fact_use(answer)
      refs = @fact_lookup_refs.values.flatten(1).uniq
      ids = refs.map(&:first).uniq
      rows = HindsightMemory.live_source_rows(@chat_id, refs) || []
      by_id = rows.index_by(&:id)
      excerpts = {}
      @fact_lookup_refs.each_value do |batch|
        shown = HindsightFactRanker.visible(by_id.values_at(*batch.map(&:first)).compact, MAX_TOOL_RESULT_LENGTH)
        excerpts.merge!(shown) { |_, old, current| old.length >= current.length ? old : current }
      end
      overlap = HindsightFactRanker.overlap(answer.to_s, "#{@text} #{@context}", excerpts)
      alog :info, "FACT_TRACE #{JSON.generate(origin: @message_id, rounds: @fact_search_rounds, retrieved: ids, visible: excerpts.keys, answer_overlap: overlap)}"
    rescue StandardError => e
      alog :warn, "fact trace unavailable: #{e.class}"
    end

    def emit_turn_metrics
      return unless @turn_metrics_active && @turn_started_at
      @turn_metrics_active = false
      @last_turn_metrics = {
        event: 'agent_turn', engine: self.class.name,
        setting: @setting,
        took_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @turn_started_at) * 1000).round,
        iterations: @turn_iterations,
        llm_calls: @turn_llm_calls,
        tool_calls: @turn_tool_calls,
        corrections: @turn_corrections,
        route: photo_lookup_requested? ? (existing_photo_lookup? ? 'photo_lookup' : 'compound_photo') : 'other',
        route_rejected: !!@route_rejected,
        search_outcome: search_outcome,
        search_count: @text_search_queries.length,
        pixels: @pixels_available ? 'available' : (@photo_source_present || @unavailable_view ? 'unavailable' : 'none'),
        status: @turn_status
      }
      alog :info, "METRIC #{JSON.generate(@last_turn_metrics)}"
    rescue => e
      LOGGER.warn "[chat=#{@chat_id}] [AGENT] metric emission failed: #{e.class}: #{e.message}" if defined?(LOGGER)
    end

    def search_outcome
      return 'chat_lookup' if @local_chat_lookup
      return 'not_required' unless factual_search_required?
      search_evidence_complete? ? 'evidence' : 'unverified'
    end
  end
end
