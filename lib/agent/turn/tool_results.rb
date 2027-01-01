module Agent
  class Turn
    private

    def dependency_scope(name, route)
      return [name] if @dependent_action_receipts.key?([name])
      if route.deliverables
        return if @action_prerequisites.key?([name])

        @action_deliverables[name] ||= route.deliverables
      end
      outputs = @action_deliverables[name]
      return [name] unless outputs
      selected = route.deliverable
      if name == 'generate_video' && selected && !outputs.include?(selected)
        origin, range = selected
        matching = outputs.select { |id, known| origin == id && known.overlap?(range) }
        return unless matching.one? && (matching.first.last.cover?(range) || range.cover?(matching.first.last))

        selected = matching.first
      end
      return unless outputs.include?(selected)

      [name, *selected]
    end

    def dependency_instruction(route, scope)
      adopted = route.source&.fetch('msg', nil).presence
      _, origin, span = scope
      instruction = origin ? adopted : @text
      deliverable = instruction[span] if span
      [adopted, @text, ("Requested output being checked: #{deliverable}" if deliverable)].compact.uniq.join("\n\n")
    end

    def discard_stale_recall(result)
      return result unless @inline_recall_results.any? { |request, raw, original, _| HindsightMemory.render(request, raw) != original }

      receipts = @compound_image_receipts + [deterministic_action_fallback(include_unverified: false)]
      ([HindsightMemory::MISS] + receipts.compact).uniq.join("\n\n")
    end

    def with_tool_progress(name, queueing: false)
      @progress.checkpoint! if @progress.respond_to?(:checkpoint!)
      unless @progress&.respond_to?(:tool_started) && @progress.respond_to?(:tool_finished)
        @progress&.call(name)
        return yield
      end

      @progress.tool_started(name)
      outcome = :failed
      begin
        result = yield
        outcome = tool_progress_outcome(name, result, queueing: queueing)
        result
      ensure
        @progress.tool_finished(name, outcome: outcome)
      end
    end

    def tool_progress_outcome(name, result, queueing:)
      return result ? :queued : :failed if queueing
      return :failed if name == 'fetch_page' && Agent::ParallelReads.page_failed?(result)
      return :finished if name == 'task_status' || !result.is_a?(Agent::ToolResult)
      return :deferred if result.deferred?
      return :done if result.image? || result.action_status == 'sent'

      result.action_status&.to_sym || :finished
    end

    # the intent to scratchpad here and surface a structured prefix to the
    # LLM. Plain String returns pass through unchanged.
    def materialize_result(result)
      return result.to_s unless result.is_a?(Agent::ToolResult)
      if result.image?
        unless result.image.is_a?(Hash) && !result.image[:data].to_s.empty?
          @unavailable_view = true
          return 'Не удалось загрузить изображение.'
        end
        @pending_images << result.image
        @pending_image_source_ids << @current_view_id
        return result.user_text
      end
      if result.action?
        payload = result.action_payload
        register_trusted_action(payload)
        @last_action_payload = payload
        return JSON.generate(payload)
      end
      return result.user_text unless result.deferred?

      intent_saved = false
      if @persist_deferred_intents
        due_at = result.retry_in_min ? (Time.now + result.retry_in_min * 60) : nil
        Agent::Scratchpad.add(@chat_id, category: 'intentions',
                              content: result.deferred_intent, due_at: due_at)
        intent_saved = true
        alog :info, "auto-remember (deferred): #{result.deferred_intent[0..120]}"
      else
        alog :info, 'auto-remember (deferred) suppressed for this turn'
      end
      payload = {
        status: 'deferred', action: 'retry_later', retry_in_min: result.retry_in_min,
        intent_saved: intent_saved, message: result.user_text
      }.compact
      register_trusted_action(payload)
      JSON.generate(payload)
    rescue => e
      alog :warn, "scratchpad add failed: #{e.class}: #{e.message}"
      result.user_text
    end
  end
end
