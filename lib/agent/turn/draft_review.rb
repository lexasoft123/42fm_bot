module Agent
  class Turn
    private

    # The caller requests another model response only for an explicit :retry.
    def review_draft(raw, messages, system_prompt, tools, i)
      stop = extract_stop_reason(raw)
      return ReadDependencies::UNAVAILABLE if unverified_single_edit?
      text = extract_text(raw)
      follow_up = pending_video_reply(messages, tools, i)
      return follow_up if follow_up
      return deterministic_status_fallback if text.to_s.strip.empty? && deterministic_status_fallback
      if text.to_s.strip.empty? && (acknowledgement = deterministic_action_fallback)
        return acknowledgement
      end
      evidence = review_sources(raw, text, messages, tools, i)
      return evidence if evidence
      return recover_blank(messages, system_prompt, tools, i, stop) if text.blank?

      # A status answer without task_status is necessarily a guess. For a
      # narrow, explicit current-user status question, perform the missing
      # read-only lookup once and feed its trusted result back to the model.
      status_args = task_status_request_args unless @draft.task_status_called || @draft.status_watchdog_fired
      if status_args
        @draft.status_watchdog_fired = true
        alog :warn, "watchdog: explicit task-status request without task_status call — checking#{status_args['task_id'] ? " ##{status_args['task_id']}" : ' recent tasks'}"
        call_id = "task_status_watchdog_#{i + 1}"
        messages << build_watchdog_call('task_status', call_id, status_args)
        result = execute_tool('task_status', status_args, native: true)
        return sanitize_telegram_identity_links(@last_status_display) if @last_status_display && status_only_request?
        messages << build_tool_result_message(call_id, result)
        return :retry
      end

      # A model refusal is a safety decision, not a failed tool call.
      if image_safety_refusal?(text) && image_request_unanswered?
        return finalize_output(text, messages: messages, system_prompt: system_prompt,
                               tools: tools, iteration: i + 1, raw: raw)
      end
      recovery = check_image_request(text, raw, messages, system_prompt, tools, i)
      return recovery if recovery

      return finalize_output(text, messages: messages, system_prompt: system_prompt,
                             tools: tools, iteration: i + 1, raw: raw)
    end

    def pending_video_reply(messages, tools, i)
      if @video_mode_retry
        if !@video_mode_nudged && i < MAX_ITERATIONS - 1 && tool_offered?(tools, 'generate_video')
          @video_mode_nudged = true
          append_user_nudge(messages, @video_mode_retry)
          return :retry
        end
        summary = video_action_summary
        return "#{summary}\nНе удалось согласовать режим для оставшегося видео." if summary

        return 'Не удалось согласовать режим видео. Задача не запущена.'
      end
      if i < MAX_ITERATIONS - 1 && (remaining_videos = video_batch_nudge)
        append_user_nudge(messages, remaining_videos)
        return :retry
      end
      nil
    end

    def review_sources(raw, text, messages, tools, i)
      if compound_photo_search_edit? && !@reference_search_nudged && @compound_image_receipts.empty?
        @reference_search_nudged = true
        append_user_nudge(messages, 'Пользователь просит использовать найденное изображение. Найди референс через google_search с media_type=reference, затем передай полученные reference_ids в generate_image.')
        return :retry
      end
      if (url = pending_direct_page) && !@direct_page_checked
        @direct_page_checked = true
        args = { 'url' => url }
        result = execute_tool('fetch_page', args, native: true)
        if @pages_attempted.include?(url)
          return WebSearch::PAGE_UNAVAILABLE if @failed_direct_page
          messages << build_watchdog_call('fetch_page', "read_link_#{i}", args)
          messages << build_tool_result_message("read_link_#{i}", result)
          return :retry
        end
      end
      if i.zero? && !tools.empty? && tools.any? { |tool| (tool[:name] || tool.dig(:function, :name)) == 'google_search' } &&
         @user_initiated && (public_nickname_web? || (!local_search_only? && !supplied_text_for_explanation? &&
           (proof_followup? || routing_text.match?(EXPLICIT_RESEARCH))))
        messages << build_assistant_message(raw)
        append_user_nudge(messages, 'Пользователь явно попросил проверить открытый источник. Вызови fetch_page для присланной ссылки или google_search для поиска, затем ответь по полученным данным.')
        @search_nudged = true
        return :retry
      end
      if factual_search_required? && !search_evidence_complete?(draft: text) && (!trusted_simple_acknowledgement || medical_factual_request?) && @text_search_queries.size < 2 && !@search_nudged && i < MAX_ITERATIONS - 1
        @search_nudged = true
        messages << build_assistant_message(raw)
        if @search_result_urls.any? && evidence_needs.any? { |clause| current_external_question?(clause) }
          append_user_nudge(messages, 'Открой найденную страницу через fetch_page и проверь актуальные данные в тексте источника. Если не удалось проверить, коротко скажи об этом.')
        else
          append_user_nudge(messages, 'Выполни google_search с media_type text для ещё не проверенной части запроса. Укажи предмет и нужные сведения. Если уже искал, попробуй другой запрос. Ответь по существу найденного. Если ответа нет, коротко скажи, чего не знаешь.')
        end
        return :retry
      end
      if !@draft.memory_reviewed && @draft.memory_reads_only && (i.zero? || @draft.sqlite_evidence.any?) &&
         !HindsightMemory::TOOLS.include?(@last_action_tool) && i < MAX_ITERATIONS - 1 &&
         unchecked_memory_gap?(text, @draft.sqlite_evidence)
        @draft.memory_reviewed = true
        messages << build_assistant_message(raw)
        hint = if @draft.sqlite_evidence.empty?
                 'Можно проверить память через hindsight_recall или knowledge_search.'
               elsif HindsightMemory.available_for_lookup?(@chat_id)
                 'Поиск в SQLite уже выполнен. Если нужен другой источник памяти, доступен hindsight_recall.'
               else
                 'Сверь ответ с результатом knowledge_search. Ответь на известную часть. Для недостающей детали достаточно «не знаю».'
               end
        append_user_nudge(messages, "Проверка черновика не нашла прямого подтверждения в фактах. #{hint} Можно ответить сразу, если деталь прямо есть в переписке. Не угадывай.")
        return :retry
      end
      nil
    end

    def recover_blank(messages, system_prompt, tools, i, stop)
      # Synthetic agent_event/cron turn: blank means the agent chose
      # silence (AgentEventHandler) — not a failure.
      return '' unless @user_initiated

      # User turn: a blank reply used to reach deliver as "" and be
      # dropped silently. Budget exhaustion won't improve on a retry of
      # the same context (and would block the loop again) → visible stub.
      if !@draft.generate_image_called &&
         (OUTPUT_BUDGET_STOPS.include?(stop.to_s) || @draft.blank_retried) &&
         !compound_image_reply? && @draft.watchdog_fired && image_request_unanswered?
        @draft.generate_image_called = true
        direct_result = dispatch_direct_image_request
        return finalize_output(direct_result, messages: messages, system_prompt: system_prompt,
                               tools: tools, iteration: i + 1) unless Agent::ErrorReporter.tool_error_result?(direct_result)
        append_user_nudge(messages, direct_image_error_nudge(direct_result))
        return :retry
      end
      linked_photo_id = proof_reply&.fetch('linked_photo_id', nil)
      scoped_visual_answer = i.zero? || (linked_photo_id && @pixel_source_ids.include?(linked_photo_id))
      if scoped_visual_answer && @pixels_available && OUTPUT_BUDGET_STOPS.include?(stop.to_s) &&
         @pending_prerequisites.empty? && !@last_action_payload && !image_request_unanswered? &&
         !ImageGen::EditIntent.requested?(@text) && !factual_search_required? && !task_status_request_args
        recovered = recover_visible_image_answer(messages, system_prompt)
        if recovered
          return finalize_output(recovered, messages: messages, system_prompt: system_prompt,
                                 tools: [], iteration: i + 1, correction_allowed: false)
        end
      end
      if OUTPUT_BUDGET_STOPS.include?(stop.to_s) || @draft.blank_retried
        alog :warn, "empty reply (iteration #{i + 1}, stop=#{stop}#{@draft.blank_retried ? ', after retry' : ''}) — returning stub"
        return SAFE_FAILURE_REPLY
      end
      # An explicit, grounded edit can proceed after an empty agent turn.
      # Provider refusals have already terminated this path above.
      if !compound_image_reply? && !@draft.generate_image_called && direct_image_edit_request?
        @draft.generate_image_called = true
        direct_result = dispatch_direct_image_edit
        return finalize_output(direct_result, messages: messages, system_prompt: system_prompt,
                               tools: tools, iteration: i + 1) unless Agent::ErrorReporter.tool_error_result?(direct_result)
        append_user_nudge(messages, direct_image_error_nudge(direct_result))
        return :retry
      end

      # One more pass WITH tools. The blank assistant turn is not
      # replayed; a draw directive gets the image nudge (watchdog)
      # instead of the generic one.
      @draft.blank_retried = true
      draw = !compound_image_reply? && !@draft.generate_image_called && !@draft.watchdog_fired && image_request_unanswered?
      @draft.watchdog_fired ||= draw
      alog :warn, "empty reply (iteration #{i + 1}, stop=#{stop}) — #{draw ? 'draw directive, nudging generate_image' : 'retrying with tools'}"
      append_user_nudge(messages, draw ? image_call_nudge_text : EMPTY_REPLY_NUDGE)
      return :retry
    end

    def check_image_request(text, raw, messages, system_prompt, tools, i)
      # Image watchdog: the agent sometimes promises/describes an image but
      # never calls generate_image — either imitating the `🎨 <caption>`
      # format from chat history, or answering an explicit draw directive
      # ("дорисуй…") with a bare promise ("ща сделаю"). If the turn ends
      # with no generate_image call in either case, nudge once and re-loop.
      hallucinated = hallucinated_image_caption?(text)
      if !compound_image_reply? && !@draft.generate_image_called && !@draft.watchdog_fired && (hallucinated || image_request_unanswered?)
        if direct_image_edit_request?
          @draft.generate_image_called = true
          direct_result = dispatch_direct_image_edit
          return finalize_output(direct_result, messages: messages, system_prompt: system_prompt,
                                 tools: tools, iteration: i + 1) unless Agent::ErrorReporter.tool_error_result?(direct_result)
          messages << build_assistant_message(raw)
          append_user_nudge(messages, direct_image_error_nudge(direct_result))
          return :retry
        end

        @draft.watchdog_fired = true
        reason = hallucinated ? '🎨 caption in text' : 'draw directive in request'
        alog :warn, "watchdog: #{reason} but no generate_image call — nudging"
        messages << build_assistant_message(raw)
        messages << build_image_call_nudge
        return :retry
      end

      # A real draw request gets one model retry so it can choose the best
      # image model and arguments. If it still returns prose/refusal instead
      # of the tool call, the chat model is no longer allowed to become a
      # policy gate: enqueue the user's request verbatim and let the image
      # backend return its own authoritative result.
      if !compound_image_reply? && !@draft.generate_image_called && @draft.watchdog_fired && image_request_unanswered?
        @draft.generate_image_called = true
        direct_result = dispatch_direct_image_request
        return finalize_output(direct_result, messages: messages, system_prompt: system_prompt,
                               tools: tools, iteration: i + 1) unless Agent::ErrorReporter.tool_error_result?(direct_result)
        messages << build_assistant_message(raw)
        append_user_nudge(messages, direct_image_error_nudge(direct_result))
        return :retry
      end
      nil
    end

    def finish_without_tools(messages, system_prompt, tools)
      # Safety: MAX_ITERATIONS hit without the agent producing a final text response.
      # Append an explicit instruction, then call without tools so the model must
      # commit to text using whatever information it has already gathered.
      alog :warn, "MAX_ITERATIONS (#{MAX_ITERATIONS}) reached, forcing no-tool finalizer"
      messages << build_tool_budget_instruction
      if compound_image_reply?
        append_user_nudge(messages, compound_image_answer_instruction(final: true))
      end
      @progress&.call(:thinking)
      statistic_ready = statistic_answer_ready?
      append_user_nudge(messages, STATISTIC_REPLY) if statistic_ready
      options = statistic_ready ? { extended_thinking: false } : {}
      text = new_gpt(messages, system_prompt, **options).call
      if text.nil? || text.strip.empty?
        alog :warn, "forced-final produced empty reply even with explicit instruction — falling back to stub"
        text = SAFE_FAILURE_REPLY
      end
      alog :info, "DONE (#{@turn_iterations} iterations, forced final)"
      finalize_output(text, messages: messages, system_prompt: system_prompt,
                      tools: tools, iteration: MAX_ITERATIONS)
    end

    # Synthetic user turn appended before the forced-final call so the model
    # stops fishing for more tools and commits to a text reply with whatever
    # it has already gathered.
    def build_tool_budget_instruction
      msg = 'Лимит вызова инструментов исчерпан. Дай пользователю текстовый ответ ' \
            'по-русски прямо сейчас, используя только уже собранную информацию. ' \
            'Не вызывай больше инструменты. Если данных мало — ответь честно по ' \
            'тому, что есть, добавив свою оценку или шутку.'
      if anthropic?
        { role: 'user', content: [{ type: 'text', text: msg }] }
      else
        { role: 'user', content: msg }
      end
    end
  end
end
