module Agent
  class Turn
    private

    def bind_status_target(tool_calls)
      expected_status = task_status_request_args
      if expected_status && expected_status['task_id']
        tool_calls.each do |tc|
          next unless tc[:name] == 'task_status' && tc[:input].is_a?(Hash) && !tc[:input].key?('task_id')
          tc[:input] = tc[:input].merge('task_id' => expected_status['task_id'])
        end
      end
      @draft.task_status_called ||= tool_calls.any? do |tc|
        tc[:name] == 'task_status' && (!expected_status || !expected_status['task_id'] || (tc[:input].is_a?(Hash) && tc[:input]['task_id'] == expected_status['task_id']))
      end
    end

    def begin_batch(tool_calls)
      @draft.memory_reads_only &&= tool_calls.all? { |tc| %w[load_messages knowledge_search hindsight_recall hindsight_reflect].include?(tc[:name]) }
      if @user_initiated && Settings.chat_gpt&.fetch('parallel_reads', true) &&
         tool_calls.any? { |call| call[:name] == 'hindsight_recall' } &&
         tool_calls.any? { |call| call[:name] == 'google_search' && call[:input].is_a?(Hash) && call[:input]['media_type'] == 'text' }
        @compound_recall = true
      end
      if HindsightMemory.fact_search?(@chat_id) && tool_calls.any? { |call| call[:name] == 'knowledge_search' }
        @fact_search_rounds += 1
        @compound_recall = true
      end
      @batch_read_kinds.clear
      @batch_reference_read = false
      @batch_history_photo_lookup = false
      @batch_history_video_lookup = false
    end

    def ordered_reads(tool_calls, i)
      # Recall receives the original request. A rewritten SQLite query can
      # describe an independent question, even within the same sentence.
      duplicate_lookup = i.zero? && tool_calls.size == 2 &&
        tool_calls.any? { |tc| tc[:name] == 'hindsight_recall' } &&
        tool_calls.any? do |tc|
          tc[:name] == 'knowledge_search' && tc[:input] == { 'query' => (@tool_ctx[:memory_question] || @text) }
        end
      ordered_calls = duplicate_lookup && tool_calls.first[:name] == 'knowledge_search' ? tool_calls.reverse : tool_calls
      # Resolve web reads before a same-batch action. A rejected search has
      # no evidence to wait for and must not suppress an independent action.
      reads, others = ordered_calls.partition do |call|
        inline_recall_call?(call) || %w[fetch_page view_image].include?(call[:name]) ||
          (!duplicate_lookup && %w[knowledge_search load_messages].include?(call[:name])) ||
          (call[:name] == 'google_search' && call[:input].is_a?(Hash) &&
           (%w[text reference].include?(call[:input]['media_type']) ||
             (compound_photo_search_edit? && call[:input]['media_type'] == 'photo')))
      end
      [reads, others, duplicate_lookup]
    end

    def finish_batch(tool_calls, raw, messages)
      interrupt_for_correction!
      if compound_image_reply? && tool_calls.any? { |call| call[:name] == 'generate_image' }
        draft = extract_text(raw).to_s.strip
        if draft.present? && !integrity_violation?(draft)
          @compound_image_draft = sanitize_telegram_identity_links(draft)
        end
      end
      if @image_mode_errors >= 2
        return deterministic_action_fallback || IMAGE_MODE_ERROR if image_only_request?
        @image_failure_notice = IMAGE_MODE_ERROR
        return :finalize
      end

      if tool_calls.one? && tool_calls.first[:name] == 'compose_song' && @last_action_tool == 'compose_song' && @single_song
        return @last_action_payload.fetch(:message) if @last_action_payload[:status] == 'failed'
        if (receipt = trusted_simple_acknowledgement)
          return receipt
        end
      end

      # The worker answers the original question in a separate verified reply.
      # End a simple memory lookup with its real queue receipt. Another model
      # turn could introduce a guess before the cited answer arrives.
      return receipt if tool_calls.one? && (receipt = simple_memory_receipt(@draft.memory_reads_only))

      # MUST stay strictly after the tool_calls.each block: openai requires
      # every tool_call answered by a `tool` message before any other role
      # appears, and the anthropic merge targets the last tool_result turn.
      inject_pending_images(messages) unless @pending_images.empty?
      nil
    end

    def simple_memory_receipt(memory_reads_only)
      return unless memory_reads_only && HindsightMemory::TOOLS.include?(@last_action_tool)
      return unless @last_action_payload&.values_at(:action, :status, :task_type, :delivery) ==
        %w[memory_lookup queued hindsight_memory pending]
      return unless @last_action_payload[:task_id].is_a?(Integer) && request_clauses.one? &&
        !factual_search_required? && !@photo_source_present && !@audio

      receipt = @last_action_payload.fetch(:message)
      @deferred_recall_receipt = receipt if @last_action_tool == 'hindsight_recall'
      receipt
    end
  end
end
