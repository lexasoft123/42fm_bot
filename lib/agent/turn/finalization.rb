module Agent
  class Turn
    private

    # Final user-visible text is a trust boundary. Providers occasionally emit
    # their private scratchpad syntax or serialize a tool call as prose. Give a
    # real user turn one bounded rewrite attempt, but never execute tool calls
    # from that attempt. Synthetic agent_event/cron turns stay silent.
    def finalize_output(text, messages:, system_prompt:, tools:, iteration:, raw: nil, correction_allowed: true)
      if @video_batch_only && (summary = video_action_summary)
        return summary + "\n#{unverified_fact_notice}" if factual_search_required? && !search_evidence_complete?
        return summary
      end

      if statistic_answer_ready?
        text = formatted_statistic(text) || unverified_search_reply
      end
      if incomplete_parallel_reads? && !@last_action_payload && !use_search_synthesis?(text)
        recovered = recover_compound_image_analysis(messages, system_prompt)
        return partial_parallel_reply unless recovered

        text = recovered
      end
      return WebSearch::PAGE_UNAVAILABLE if @failed_direct_page && !@text_search_evidence
      text = sanitize_telegram_identity_links(text.to_s)
      if private_proof_followup? && proof_reply&.fetch('quote', nil).present? &&
         !recognizes_private_quote?(text)
        return 'Вижу выделенную цитату. Для подтверждения авторства нужна исходная реплика в истории этой темы.'
      end
      # A confirmed image-only action needs the queue receipt that the
      # responder can fold into the live job status. The draw watchdog only
      # recognizes requests it can safely dispatch without a model tool call.
      if @grounded_single_artifact && !@answering_correction
        acknowledgement = trusted_simple_acknowledgement
        return acknowledgement if acknowledgement
      end
      if !@answering_correction && @user_initiated && @last_action_tool == 'generate_image' &&
         (@latest_evidence.one? || (@last_status_result && @compound_image_receipts.one?)) && image_only_request?
        acknowledgement = trusted_simple_acknowledgement
        return acknowledgement if acknowledgement
      end
      if @last_action_tool.to_s == 'generate_image' && !compound_image_reply? && text.match?(/(?:переписал|изменил|скорректировал|адаптировал|смягчил|переформулировал|rewrite|rewrote|modified|revised|adjusted).{0,80}(?:промпт|запрос|описани|prompt|request)|(?:рисую|генерирую|передал).{0,20}\bбез\s/iu)
        acknowledgement = trusted_simple_acknowledgement
        return factual_search_required? && !search_evidence_complete? ? "#{acknowledgement}\n#{unverified_fact_notice}" : acknowledgement if acknowledgement
      end
      action_text = action_outcome_message(text)
      if action_text
        action_text = append_trusted_task_ids(action_text)
        return action_text + "\n#{unverified_fact_notice}" if factual_search_required? && !search_evidence_complete?
        return action_text
      end
      if (text == SAFE_FAILURE_REPLY || integrity_violation?(text)) && (acknowledgement = deterministic_action_fallback)
        return acknowledgement
      end
      if status_only_request? && @last_status_display
        return sanitize_telegram_identity_links(@last_status_display)
      end
      return @historical_edit_error if @historical_edit_error
      return @source_overflow_error if @source_overflow_error
      if @photo_generation_blocked && !@photo_subject_matched && !@last_action_payload &&
         text.to_s.match?(/(?:генератор|генераци|нарисова|сгенерир|generate_image)/i)
        @photo_clarification = true
      end
      return 'Уточни, чьё или какое фото нужно найти.' if @photo_clarification
      target_missing = if @expected_photo_ids.any?
        @expected_photo_ids.any? { |id| !@pixel_source_ids.include?(id) }
      elsif @photo_source_present
        @vision_image.nil?
      else
        !@pixels_available
      end
      target_missing ||= @current_photo_required && @tool_ctx[:photo_source_message_id].nil? && @vision_image.nil?
      if target_missing && (@explicit_photo_ids.any? || @unavailable_view || (@photo_source_present && visual_inspection_request?))
        if @explicit_photo_ids.any? && ImageGen::EditIntent.requested?(@text) && (acknowledgement = trusted_simple_acknowledgement)
          return acknowledgement + "\n#{unverified_fact_notice}" if factual_search_required? && !search_evidence_complete?
          return acknowledgement
        end
        return 'Не удалось посмотреть фото: изображение недоступно модели. Попробуй отправить его ещё раз.'
      end
      if exact_quote_request? || (attribution_request?(@text) && quoted_passages(text).any?)
        quote_text, companion = split_quote_answer(text)
        quote_reply = sourced_quote_reply(quote_text)
        if compound_quote_request? && !quote_explanation_requested?
          fact_reply = sourced_quote_companion(companion)
          return sanitize_telegram_identity_links([quote_reply || 'Точной цитаты у меня нет.',
            fact_reply || 'По второй части ответа пока нет.'].uniq.join("\n\n"))
        end
        if quote_reply
          parts = [quote_reply]
          parts << companion if companion.present? && !integrity_violation?(companion)
          return sanitize_telegram_identity_links(parts.join("\n\n"))
        end
        acknowledgement = trusted_simple_acknowledgement
        return acknowledgement + "\n#{unverified_fact_notice}" if acknowledgement
        return 'Точной цитаты у меня нет.'
      end
      if factual_search_required? && !search_evidence_complete?
        acknowledgement = trusted_simple_acknowledgement
        return acknowledgement + "\n#{unverified_fact_notice}" if acknowledgement
        return unverified_search_reply
      end
      return append_trusted_task_ids(text) unless integrity_violation?(text)

      acknowledgement = trusted_simple_acknowledgement if operational_claims(text).any?
      return acknowledgement if acknowledgement

      alog :warn, "final-output integrity violation (iteration #{iteration})"
      return '' unless @user_initiated

      if correction_allowed && raw && iteration < MAX_ITERATIONS
        @turn_corrections += 1 if @turn_metrics_active
        correction_messages = messages.dup
        correction_messages << build_assistant_message(raw)
        append_user_nudge(correction_messages, INTEGRITY_NUDGE)
        corrected_raw = request_model(correction_messages, system_prompt, tools)
        if corrected_raw && extract_tool_calls(corrected_raw).empty?
          corrected = extract_text(corrected_raw).to_s
          return finalize_output(corrected, messages: correction_messages, system_prompt: system_prompt,
                                 tools: tools, iteration: iteration + 1, raw: corrected_raw,
                                 correction_allowed: false)
        else
          alog :warn, 'integrity correction returned a tool call or no response; tool call not executed'
        end
      end

      append_trusted_task_ids(deterministic_safe_output(text))
    rescue GptMaster::BalanceError, GptMaster::RefusalError
      raise
    rescue => e
      alog :warn, "final-output integrity gate failed: #{e.class}: #{e.message}"
      @user_initiated ? SAFE_FAILURE_REPLY : ''
    end

    def unverified_single_edit?
      @pending_prerequisites[['generate_image']] == 'read' && @pending_prerequisites.one? &&
        !@last_action_payload && @photo_source_present && direct_image_edit_request? &&
        !compound_image_reply? && !factual_search_required? && !task_status_request_args
    end

    def image_only_request?
      clauses = request_clauses
      clauses.one? && !compound_image_reply? && !factual_search_required?
    end

    def compound_image_reply?
      return @image_text_deliverable unless @image_text_deliverable.nil?

      (@image_step_proposed || draw_requested?) && request_clauses.any? { |clause| clause.match?(IMAGE_TEXT_REQUEST) }
    end

    def compound_image_answer_instruction(final: false)
      instruction = if final
        'Ответь на текстовую часть запроса. Статус изображения сообщит бот. Не обещай будущих действий.'
      else
        'Дай запрошенный анализ текстом в этом же ходе. Если вызываешь генерацию, напиши анализ перед вызовом. Для новой иллюстрации используй только подтверждённые детали и не указывай исходное фото.'
      end
      urls = @opened_search_pages.keys.last(8)
      return instruction if urls.empty?

      "#{instruction} Отдели выводы от непроверенных утверждений. Для каждого раздела с фактами вставь Markdown-ссылку на точный адрес прочитанной страницы, например [источник](#{urls.first}). Допустимые адреса: #{urls.join(' ')}"
    end

    def recover_compound_image_analysis(messages, system_prompt)
      return unless compound_image_reply? && @opened_search_pages.any?

      synthesis = messages.dup
      append_user_nudge(synthesis, compound_image_answer_instruction(final: true))
      answer = Timeout.timeout(OPTIONAL_REVIEW_SECONDS * 4) do
        new_gpt(synthesis, system_prompt, extended_thinking: false).call
      end
      answer if use_search_synthesis?(answer)
    rescue Timeout::Error
      nil
    end

    def image_operation(args, context)
      args = {} unless args.is_a?(Hash)
      request = context[:user_initiated] && context[:request_text].present? ? context[:request_text] : args['prompt'].to_s
      photo_present = context[:photo_source_present] || context[:image].is_a?(Hash)
      editing = Array(args['reference_ids']).any? || compound_photo_search_edit? ||
        Array(args['source_message_ids']).any? { |id| id.to_i.positive? } ||
        ImageGen::EditIntent.edit_requested?(args, request: request, photo_present: photo_present)
      editing ? 'edit' : 'create'
    end

    def join_image_reply(text, notice)
      return text unless notice.present? && !text.to_s.include?(notice)
      return notice if text == SAFE_FAILURE_REPLY || text.blank?

      "#{text}\n\n#{notice}"
    end

    def trusted_simple_acknowledgement
      payload = @last_action_payload
      return unless payload.is_a?(Hash)
      return unless %w[generate_image generate_video make_award compose_song add_vocals cover_audio cover_art convert_to_wav separate_vocals cancel_task].include?(@last_action_tool.to_s)
      status = (payload[:status] || payload['status']).to_s
      return unless %w[queued cancelled].include?(status)
      phase = (payload[:phase] || payload['phase']).to_s
      return if status == 'queued' && !['', 'queued'].include?(phase)
      task_id = payload[:task_id] || payload['task_id']
      return unless task_id.is_a?(Integer) && task_id.positive?
      status == 'cancelled' ? "Задача ##{task_id} отменена до начала работы." : "Задача ##{task_id} поставлена в очередь."
    end

    def recognizes_private_quote?(text)
      selected = proof_reply.fetch('quote')
      return false if text.match?(/(?:не вижу|не нахожу|нет|без).{0,75}(?:цитат|выделенн\S* фрагмент)|цитат\S*\s+(?:нет|не передана)/i)

      text.include?(selected) ||
        text.match?(/(?:вижу|ты выделил(?:а)?|передан[ао])\s+(?:выделенн\S*\s+)?(?:цитат|фрагмент)/i)
    end

    def deterministic_action_fallback(include_unverified: true)
      if @last_action_tool == 'generate_image' && @last_action_payload&.fetch(:status, nil) == 'failed' &&
         !factual_search_required?
        return [video_action_summary, @last_action_payload.fetch(:message)].compact.join("\n")
      end
      acknowledgement = trusted_simple_acknowledgement
      if !acknowledgement && @last_action_tool.to_s != 'task_status' && @last_action_payload.is_a?(Hash)
        status = (@last_action_payload[:status] || @last_action_payload['status']).to_s
        if %w[queued sent cancelled].include?(status)
          acknowledgement = action_outcome_message(JSON.generate(@last_action_payload))
          acknowledgement = append_trusted_task_ids(acknowledgement) if acknowledgement
        end
      end
      if (video_summary = video_action_summary)
        acknowledgement = [video_summary, (acknowledgement unless @last_action_tool == 'generate_video')].compact.join("\n")
      end
      return unless acknowledgement
      acknowledgement = sanitize_telegram_identity_links(acknowledgement)
      include_unverified && factual_search_required? && !search_evidence_complete? ? "#{acknowledgement}\n#{unverified_fact_notice}" : acknowledgement
    end

    def video_action_summary
      accepted = @video_results.select { |_, result| result.task_id && %w[queued sent].include?(result.action_status) }
      return if accepted.empty?

      outputs = @action_deliverables['generate_video'] || []
      total = outputs.presence&.size || 1
      receipts = accepted.values.map(&:display_text)
      missing = total - accepted.size
      if missing.positive?
        receipts << "Поставлено видеозадач: #{accepted.size} из #{total}. Остальные не запущены."
        started = accepted.keys.map { |scope| scope.drop(1) }
        started_labels = started.filter_map { |location| @video_output_labels[location].presence }
        receipts << "Приняты — #{started_labels.join(', ')}." if started_labels.size == accepted.size
        unstarted = outputs - started
        labels = unstarted.filter_map { |location| @video_output_labels[location].presence }
        receipts << "Без запуска — #{labels.join(', ')}." if labels.size == missing
        failures = @video_results.values.filter_map { |result| result.display_text || result.user_text if result.action_status == 'failed' }
        failures << VideoGen::Tool.rate_limit_reply(@chat_id, role: @user.role) if failures.empty? &&
          RateLimiter.exceeded?(@chat_id, 'video', role: @user.role)
        receipts.concat(failures)
      end
      sanitize_telegram_identity_links(receipts.compact.uniq.join("\n"))
    end

    def video_batch_nudge
      return if @video_batch_nudged || @video_output_labels.empty? || @video_results.empty?
      return if RateLimiter.exceeded?(@chat_id, 'video', role: @user.role)

      pending = @video_output_labels.filter_map do |location, label|
        label if !@video_results.key?(['generate_video', *location]) && label.present?
      end
      return if pending.empty?

      @video_batch_nudged = true
      "Ещё не запущены запрошенные варианты: #{pending.join(' | ')}. " \
        'Вызови generate_video отдельно для каждого из них в одном ходе, сохранив исходники. Не повторяй ранее созданные задачи.'
    end

    def deterministic_status_fallback
      return unless @last_status_display && status_only_request?
      sanitize_telegram_identity_links(@last_status_display)
    end
  end
end
