module Agent
  class Turn
    private

    def alog(level, msg)
      LOGGER.send(level, "[chat=#{@chat_id}] [AGENT] #{msg}")
    end

    def new_gpt(messages, system_prompt, **options)
      @turn_llm_calls += 1 if @turn_metrics_active
      GptMaster.new(messages, setting: @setting,
                    chat_id: @chat_id, user_uid: @user&.uid, purpose: 'agent',
                    system_prompt: system_prompt, report_errors: @report_errors,
                    debug_dump: !@web_tool_seen && referenced_urls.empty?, **options)
    end

    def request_model(messages, system_prompt, tools, live_answer: false)
      interrupt_for_correction!
      if @shared_job_status && !@job_status_nudged && @shared_job_status.jobs.exists?
        append_user_nudge(messages, 'Ход и номера фоновых задач уже видны в статусе Telegram. ' \
                                    'Ответь только на отдельную содержательную часть запроса. Если требуется лишь фоновая работа, верни (skip).')
        @job_status_nudged = true
      end
      response = if @progress.respond_to?(:during_provider_request)
        @progress.during_provider_request { call_model(messages, system_prompt, tools, live_answer: live_answer) }
      else
        call_model(messages, system_prompt, tools, live_answer: live_answer)
      end
      interrupt_for_correction!
      response
    end

    def interrupt_for_correction!
      throw :telegram_answer_corrected if @progress.respond_to?(:correction_pending?) && @progress.correction_pending?
    end

    def finish_turn_corrections(result)
      return result unless @progress.respond_to?(:finish_corrections)

      while (corrections = @progress.finish_corrections).any?
        if @correction_context
          messages, system_prompt = @correction_context
          complete_interrupted_tool_turn(messages)
        else
          system_prompt, content = build_initial_content
          messages = build_initial_messages(content)
          @correction_context = [messages, system_prompt]
        end
        @answering_correction = true
        guidance = 'Учти уточнение и уже полученные результаты. Новые инструменты недоступны. ' \
                   'Если данных для уточнения не хватает, скажи об этом.'
        append_user_nudge(messages, "Уточнение автора к текущему ответу: #{corrections.to_json}\n#{guidance}")
        raw = catch(:telegram_answer_corrected) { request_model(messages, system_prompt, []) }
        next unless raw && extract_tool_calls(raw).empty?

        corrected = extract_text(raw).to_s.strip
        next if corrected.empty?

        result = finalize_output(corrected, messages: messages, system_prompt: system_prompt,
                                tools: [], iteration: MAX_ITERATIONS, correction_allowed: false)
      end
      return result unless @answering_correction

      receipt = deterministic_action_fallback
      receipts = (@compound_image_receipts + [receipt]).compact.uniq
      return result.presence || SAFE_FAILURE_REPLY if receipts.empty?

      receipts.reduce(result) { |reply, notice| join_image_reply(reply, notice) }
    end

    def complete_interrupted_tool_turn(messages)
      index = messages.rindex { |message| (message[:role] || message['role']) == 'assistant' }
      return unless index

      assistant = messages.fetch(index).with_indifferent_access
      if anthropic?
        ids = Array(assistant[:content]).filter_map { |block| block[:id] if block.is_a?(Hash) && block[:type] == 'tool_use' }
        sent = messages.drop(index + 1).flat_map do |message|
          Array(message[:content]).filter_map { |block| block[:tool_use_id] if block.is_a?(Hash) && block[:type] == 'tool_result' }
        end
      else
        ids = Array(assistant[:tool_calls]).map { |call| call[:id] }
        sent = messages.drop(index + 1).filter_map { |message| message[:tool_call_id] || message['tool_call_id'] }
      end
      (ids - sent).each do |id|
        messages << build_tool_result_message(id, 'Вызов прерван уточнением пользователя до получения результата.')
      end
    end

    def call_model(messages, system_prompt, tools, live_answer:)
      @progress.checkpoint! if @progress.respond_to?(:checkpoint!)
      statistic_ready = statistic_answer_ready?
      if statistic_ready
        messages = messages.dup
        append_user_nudge(messages, STATISTIC_REPLY)
      end
      options = statistic_ready ? { extended_thinking: false } : {}
      gpt = new_gpt(messages, system_prompt, **options)
      return gpt.call_raw(tools: tools) unless @progress
      return gpt.call_raw(tools: tools, progress: @progress) unless @progress.respond_to?(:preview_answer)

      @progress.preview_answer(nil)
      return gpt.call_raw(tools: tools, progress: @progress) unless !statistic_ready && live_answer && live_answer_allowed?

      gpt.call_raw(tools: tools, progress: @progress) do |text|
        @progress.preview_answer(safe_live_answer(text))
      end
    end

    def recover_visible_image_answer(messages, system_prompt)
      @progress&.call(:thinking)
      retry_messages = messages.dup
      append_user_nudge(retry_messages, 'Коротко ответь по видимым деталям исходного фото. Если текст мелкий или знак неразборчив, скажи об этом и не угадывай точное чтение.')
      answer = Timeout.timeout(IMAGE_ANSWER_RECOVERY_SECONDS) do
        new_gpt(retry_messages, system_prompt, extended_thinking: false).call_raw(tools: [])
      end
      return unless answer && extract_tool_calls(answer).empty?
      return if OUTPUT_BUDGET_STOPS.include?(extract_stop_reason(answer).to_s)

      extract_text(answer).to_s.strip.presence
    rescue Timeout::Error
      alog :warn, 'visual answer recovery timed out'
      nil
    end

    def live_answer_allowed?
      @user_initiated && !@video_mode_retry && @pending_prerequisites.empty? && @inline_recall_results.empty? && !incomplete_parallel_reads? && !@failed_direct_page && !pending_direct_page && !@public_nickname_search && !local_search_only? && !personal_event_context? &&
        !factual_search_required? && !medical_factual_request? && !exact_quote_request? &&
        !attribution_request?(@text) && !proof_followup? && !private_proof_followup? &&
        !task_status_request_args && !operational_followup_request? && !image_request_unanswered? &&
        !photo_lookup_requested? && !image_content_question? && !@last_action_payload
    end

    def safe_live_answer(text)
      return if text.to_s.strip.empty? || text.lstrip.start_with?('{', '[')
      return if text.match?(/\A\s*\x60{3}\s*(?:json|xml)\b/i)
      return if integrity_violation?(text) || sanitize_telegram_identity_links(text) != text

      text
    end

    def truncate(str)
      str.length > MAX_TOOL_RESULT_LENGTH ? str[0...MAX_TOOL_RESULT_LENGTH] + '...' : str
    end

    # --- Provider-specific methods ---

    def anthropic?
      @api_type == 'anthropic'
    end

    def extract_tool_calls(raw)
      if anthropic?
        (raw['content'] || []).select { |b| b['type'] == 'tool_use' }.map do |b|
          { id: b['id'], name: b['name'], input: b['input'] || {} }
        end
      else
        (raw.dig('choices', 0, 'message', 'tool_calls') || []).map do |tc|
          args = begin; JSON.parse(tc['function']['arguments']); rescue; {}; end
          { id: tc['id'], name: tc['function']['name'], input: args }
        end
      end
    end

    def extract_text(raw)
      if anthropic?
        text_block = (raw['content'] || []).find { |b| b['type'] == 'text' }
        text_block&.dig('text')
      else
        raw.dig('choices', 0, 'message', 'content')
      end
    end

    def extract_stop_reason(raw)
      if anthropic?
        raw['stop_reason']
      else
        raw.dig('choices', 0, 'finish_reason')
      end
    end

    def build_assistant_message(raw)
      if anthropic?
        { role: 'assistant', content: raw['content'] }
      else
        raw.dig('choices', 0, 'message')
      end
    end

    def build_tool_result_message(tool_call_id, result)
      if anthropic?
        { role: 'user', content: [{ type: 'tool_result', tool_use_id: tool_call_id, content: result }] }
      else
        { role: 'tool', tool_call_id: tool_call_id, content: result }
      end
    end
  end
end
