module Agent
  class Turn
    private

    Prepared = Data.define(:messages, :system_prompt, :tools)
    DraftState = Struct.new(:generate_image_called, :watchdog_fired, :blank_retried, :memory_reads_only,
                            :memory_reviewed, :sqlite_evidence, :task_status_called, :status_watchdog_fired)

    def prepare_turn
      return 'Сейчас недоступна модель для просмотра вложения.' if @visual_preview && !@vision_image

      personal_event_context?
      if @personal_event_unresolved
        return 'Ты спрашиваешь о событии с участником чата или хочешь общую информацию о болезни?'
      end
      return PROOF_CLARIFICATION if proof_followup? && !private_proof_followup? && !proof_subject

      if @user_initiated && @photo_source_present && ImageGen::EditIntent.age_change?(@text) &&
         !ImageGen::EditIntent.explicit_adult_age?(@text)
        return 'Укажи конкретный взрослый возраст для правки фотографии.'
      end

      if photo_lookup_requested?
        subject = photo_lookup_subject
        unless subject&.any? { |token| !token.match?(SUBJECT_PRONOUN) }
          @photo_clarification = true
          return 'Уточни, чьё или какое фото нужно найти.'
        end
      end
      system_prompt, user_content = build_initial_content
      messages = build_initial_messages(user_content)
      @correction_context = [messages, system_prompt] if @progress.respond_to?(:finish_corrections)
      tools = tool_definitions
      @draft = DraftState.new(memory_reads_only: true, sqlite_evidence: [])
      alog :info, "START engine=#{self.class.name} role=#{@user.role}"

      if WebSearch.enabled? && @tools_enabled && @user_initiated && !local_search_only? && !personal_event_context? &&
         (prior_search = WebSearch.refinement_context(@text, chat_id: @chat_id, thread_id: @tool_ctx[:forum_thread_id],
           reply_id: @tool_ctx[:reply_to_message_id], forum_chat: @tool_ctx[:forum_chat]))
        append_user_nudge(messages, "Пользователь уточняет предыдущий поиск. Исходный вопрос и поисковый запрос: #{prior_search.to_json}")
      end

      if @user_initiated && @tools_enabled && !@photo_source_present &&
         (photo = ToolRouting.linked_replies(@tool_ctx).find { |row| row['photo'] })
        append_user_nudge(messages, "В цепочке ответа доступно исходное фото ##{photo.fetch('id')}. Для правки передай этот id в source_message_ids. Просмотр пикселей нужен только если без него нельзя выполнить запрос.")
      end

      if image_content_question?
        # GptChat may know the reply target even if its first download failed.
        id = @tool_ctx[:photo_source_message_id]
        if !@pixel_source_ids.include?(id) && @tools_enabled && !local_search_only? && can_view_image? &&
           ToolRegistry.find('view_image') && !@excluded_tools.include?('view_image')
          args = { 'message_id' => id }
          call_id = "inspect_reply_#{id}"
          messages << build_watchdog_call('view_image', call_id, args)
          messages << build_tool_result_message(call_id, execute_tool('view_image', args, native: true))
          inject_pending_images(messages) unless @pending_images.empty?
        end
        return 'Не удалось рассмотреть это изображение. Пришли его ещё раз.' unless @pixel_source_ids.include?(id)
        append_user_nudge(messages, 'Ответь коротко о содержимом именно этого изображения. Если детали не видно, так и скажи.')
      end

      Prepared.new(messages, system_prompt, tools)
    end

    def tool_definitions
      return [] unless @tools_enabled

      ToolRegistry.definitions_for(user_role: @user.role, api_type: @api_type, exclude_names: tool_exclusions)
    end

    def tool_exclusions
      exclusions = @excluded_tools.dup
      exclusions << 'generate_image' if existing_photo_lookup?
      exclusions << 'generate_video' unless @user_initiated && defined?(VideoGen) && VideoGen.enabled?
      exclusions |= HindsightMemory::TOOLS unless @user_initiated && HindsightMemory.available_for_lookup?(@chat_id)
      exclusions |= %w[google_search fetch_page] if personal_event_context?
      if local_search_only?
        local_tools = ['load_messages']
        local_tools << 'knowledge_search' if local_fact_search?
        local_tools.concat(%w[view_image generate_image]) if @history_photo_request
        local_tools << 'generate_video' if @history_video_request
        local_tools << 'google_search' if public_nickname_web?
        exclusions |= ToolRegistry.tools.map(&:name) - local_tools
      end
      exclusions
    end

    def available_tools(tools, messages)
      tools = tools.reject do |definition|
        name = definition[:name] || definition.dig(:function, :name)
        (name == 'knowledge_search' && @fact_search_rounds >= MAX_FACT_SEARCH_ROUNDS) ||
          (name == 'generate_image' && @compound_image_acknowledgement)
      end
      if @compound_image_acknowledgement && !@compound_image_completion_nudged
        @compound_image_completion_nudged = true
        append_user_nudge(messages, "Иллюстрация уже в очереди. Заверши текстовую часть. Статус задачи добавит бот.")
      end
      if compound_image_reply? && @opened_search_pages.any? && !@compound_image_nudged
        @compound_image_nudged = true
        append_user_nudge(messages, compound_image_answer_instruction)
      end
      tools
    end
  end
end
