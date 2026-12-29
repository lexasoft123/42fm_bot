module Agent
  class Turn
    private

    def tool_offered?(definitions, name)
      definitions.any? { |definition| (definition[:name] || definition.dig(:function, :name)) == name }
    end

    # One proposal, including its resolved target and cache keys. Preparation
    # steps return a tool reply to stop, or nil to continue with the same call.
    Invocation = Struct.new(:name, :input, :context, :same_batch, :native, :tool, :route, :scope,
                            :media_key, :cache_key, keyword_init: true)

    def execute_tool(name, input, same_batch: false, native: false)
      if @turn_metrics_active
        label = name == 'load_skill' || ToolRegistry.find(name) ? name : 'unknown'
        @attempted_tools[label] += 1
      end
      call = Invocation.new(name: name, input: input, context: @tool_ctx, same_batch: same_batch, native: native)
      reply = check_availability(call, inline: block_given?) ||
              bind_search_input(call) ||
              bind_message_sources(call) ||
              resolve_tool_route(call) ||
              prepare_media(call) ||
              verify_prerequisite(call) ||
              bind_outputs(call)
      return reply if reply
      record_tool_dispatch(call.tool.name, call.input) if @turn_metrics_active
      return yield(call.tool, call.input, call.context, call.route) if block_given?

      result = invoke_handler(call)
      record_read_result(call, result)
      output = format_tool_result(call, record_action_result(call, result))
      cache_tool_reply(call, output)
    rescue => e
      @failed_direct_page = true if name == 'fetch_page' && input.is_a?(Hash) && input['url'] == preferred_page_url
      alog :error, "tool #{name} error: #{e.class}"
      failure = Agent::ErrorReporter.tool_result(source: "tool.#{name}", error: e)
      cache_tool_reply(call, failure)
    end

    def cache_tool_reply(call, output)
      @media_search_results[call.media_key] = output if call.media_key
      @image_call_cache[call.cache_key] = output if call.cache_key
      output
    end

    def check_availability(call, inline:)
      name, input = call.name, call.input
      return @compound_image_acknowledgement if name == 'generate_image' && @compound_image_acknowledgement

      @progress.checkpoint! if @progress.respond_to?(:checkpoint!)
      if @progress.respond_to?(:correction_pending?) && @progress.correction_pending?
        return 'Действие не выполнено: автор прислал уточнение к запросу.'
      end
      @web_tool_seen = true if %w[fetch_page google_search].include?(name)
      @turn_tool_calls += 1 if @turn_metrics_active
      unless @tools_enabled
        alog :warn, "blocked tool #{name} while tools are disabled"
        return JSON.generate(status: 'error', source: "tool.#{name}",
                             message: 'tools are disabled for this turn')
      end
      if Agent::ToolRegistry.find(name)&.effect == :paid && status_only_request?
        return 'Запрошен только статус. Не запускай новую платную задачу.'
      end
      if name == 'knowledge_search' && @fact_search_rounds > MAX_FACT_SEARCH_ROUNDS
        return 'Поиск в памяти завершён. Ответь по найденному и скажи, чего не знаешь.'
      end
      return @video_receipt if name == 'generate_video' && @video_receipt
      return 'Ищи факты чата через knowledge_search.' if HindsightMemory::TOOLS.include?(name) && HindsightMemory.fact_search?(@chat_id)

      if name == 'google_search' && input.is_a?(Hash) && input['media_type'] == 'text' && @statistic_search_this_iteration
        return DEFERRED_STATISTIC_SEARCH
      end
      return IMAGE_MODE_ERROR if name == 'generate_image' && @image_mode_errors >= 2 && image_only_request?
      if name == 'hindsight_recall'
        return @inline_recall_reply if @inline_recall_reply
        return HindsightMemory::OFFLINE if @compound_recall && !inline
      end

      if %w[google_search fetch_page].include?(name.to_s) && personal_event_context?
        return 'Это вопрос о прошлом событии в чате. Проверь локальные факты или историю.'
      end
      if @excluded_tools.include?(name.to_s)
        alog :warn, "blocked excluded tool #{name}"
        return JSON.generate(status: 'error', source: "tool.#{name}",
                             message: 'tool is unavailable for this turn')
      end
      image_input_error(input) if name == 'generate_image'
    end

    def image_input_error(input)
      if image_source_overflow?(input)
        @route_rejected = true
        @source_overflow_error = 'Слишком много исходных сообщений. Выбери не более 24 и попробуй снова.'
        return (@image_overflow_response ||= JSON.generate(status: 'error', source: 'tool.generate_image', message: @source_overflow_error))
      end

      if existing_photo_lookup?
        @route_rejected = true
        @photo_generation_blocked = true
        return JSON.generate(status: 'error', source: 'tool.generate_image',
                             message: 'Ищи готовое фото через google_search с media_type=photo или уточни, кого искать.')
      end
    end

    def bind_search_input(call)
      name, input = call.name, call.input
      if name == 'fetch_page'
        urls = referenced_urls + @search_result_urls
        return 'Укажи ссылку из запроса, сообщения, на которое ответили, или результатов поиска.' unless input.is_a?(Hash) && urls.include?(input['url'])
        if @statistic_source_attempts&.include?(input['url']) && (page = @opened_search_pages[input['url']])
          return JSON.generate(url: input['url'], page_text: page)
        end
      end
      if %w[google_search fetch_page].include?(name) && supplied_text_for_explanation? &&
         !(name == 'fetch_page' && URI::DEFAULT_PARSER.extract(@text, %w[http https]).include?(input['url']))
        return 'Объясни исходный текст пользователя. В этом запросе не нужно искать или перепроверять источник.'
      end
      public_lookup = name == 'google_search' && public_nickname_web? && !private_proof_followup?
      input = { 'query' => @public_nickname_search.fetch(:query), 'media_type' => 'text' } if public_lookup
      history_image_tool = @history_photo_request && %w[view_image generate_image].include?(name)
      history_video_tool = @history_video_request && name == 'generate_video'
      fact_lookup = name == 'knowledge_search' && local_fact_search?
      if local_search_only? && name != 'load_messages' && !history_image_tool && !history_video_tool && !public_lookup && !fact_lookup
        return 'Проверяй переписку по сообщениям этого чата. Внешний поиск для этой проверки не нужен.'
      end
      if name == 'google_search' && local_photo_lookup? && input.is_a?(Hash) && %w[photo reference gif].include?(input['media_type'])
        return 'Нужны фото из переписки. Используй load_messages с photos_only=true.'
      end
      if name == 'google_search' && input.is_a?(Hash) && input['media_type'] == 'text' &&
         @user_initiated && !public_lookup && !proof_followup? && !@direct_link_hint_given &&
         !@excluded_tools.include?('fetch_page') && ToolRegistry.find('fetch_page') &&
         !@text.match?(EXPLICIT_RESEARCH) && (url = preferred_page_url) && !@pages_attempted.include?(url)
        @direct_link_hint_given = true
        return "В сообщении есть точная ссылка: #{url}. Если вопрос о ней, вызови fetch_page. Для отдельного вопроса об источниках можно продолжить веб-поиск."
      end

      if name == 'google_search' && !public_lookup && proof_followup?
        return PROOF_CLARIFICATION unless proof_subject
        return 'Для проверки утверждения нужен текстовый поиск.' unless input.is_a?(Hash) && input['media_type'] == 'text'

        input = input.merge('query' => proof_subject)
      end
      if name.to_s == 'google_search' && input.is_a?(Hash) && %w[photo gif reference].include?(input['media_type']) && photo_lookup_requested?
        subject = photo_lookup_subject
        unless subject && photo_query_matches_subject?(subject, input['query'])
          @route_rejected = true
          @photo_clarification = true unless @photo_subject_matched
          return subject ? "Поисковый запрос не совпадает с заявкой. Повтори поиск, сохранив объект: #{subject.join(' ')}." :
            'Уточни, чьё или какое фото нужно найти.'
        end
        @photo_clarification = false
        @photo_subject_matched = true
      end

      call.input = input
      nil
    end

    def bind_message_sources(call)
      name, input = call.name, call.input
      if name.to_s == 'task_status' && image_content_question?
        return 'Вопрос о содержимом изображения. Ответь по видимым деталям.'
      end
      expected_status = task_status_request_args if name.to_s == 'task_status'
      if expected_status && expected_status['task_id'] && input.is_a?(Hash) && input['task_id'] != expected_status['task_id']
        return 'Номер задачи не соответствует запросу пользователя; проверь указанную задачу.'
      end

      if name.to_s == 'generate_image' && @user_initiated && (@photo_source_present || @explicit_photo_ids.any?) &&
         visual_inspection_request? && !draw_requested? && !ImageGen::EditIntent.requested?(@text)
        @route_rejected = true
        return 'Для просмотра фото используй view_image, а не генерацию.'
      end

      if name.to_s == 'generate_image' && attachment_only_edit?
        input = input.is_a?(Hash) ? input.dup : {}
        input.delete('source_message_ids')
        input['edit_source'] = true
      end

      effective_ctx = @tool_ctx
      if name.to_s == 'generate_image' && @history_photo_request && !referenced_attached_photo?
        effective_ctx = effective_ctx.merge(image: nil, photo_source_present: false, photo_source_message_id: nil)
      end

      if name.to_s == 'hindsight_recall' && input.is_a?(Hash) && input['target'] == 'reply_content' && (target = proof_reply)
        subject = target['quote'].presence || target['msg']
        effective_ctx = @tool_ctx.merge(recall_subject: subject.to_s.strip[0, 500])
      end
      if name.to_s == 'generate_image' && @user_initiated && @explicit_photo_ids.any?
        unless ImageGen::EditIntent.requested?(@text) || draw_requested?
          @route_rejected = true
          return 'Для просмотра или сравнения фото используй view_image, а не генерацию.'
        end
        scope = Message.where(chat_id: @chat_id, message_id: @explicit_photo_ids)
        scope = scope.where(message_thread_id: @tool_ctx[:forum_thread_id]) if @tool_ctx[:forum_chat] || @tool_ctx[:forum_thread_id]
        available = scope.where.not(attachment_photo_file_id: [nil, '']).pluck(:message_id).uniq
        unless (@explicit_photo_ids - available).empty?
          @route_rejected = true
          @historical_edit_error = 'Не удалось найти исходное фото в указанных сообщениях. Пришли его ещё раз.'
          return @historical_edit_error
        end
        input = (input.is_a?(Hash) ? input.dup : {})
        input['source_message_ids'] = @explicit_photo_ids.dup
        input['edit_source'] = true
        if referenced_attached_photo?
          if !source_image_available? && !@tool_ctx[:photo_source_message_id].to_i.positive?
            @route_rejected = true
            @historical_edit_error = 'Не удалось загрузить прикреплённое фото. Пришли его ещё раз.'
            return @historical_edit_error
          end
        else
          # Do not silently add an unrelated current attachment.
          effective_ctx = @tool_ctx.merge(image: nil, photo_source_present: false, photo_source_message_id: nil)
        end
      end
      call.input = input
      call.context = effective_ctx
      nil
    end

    def resolve_tool_route(call)
      name, input, effective_ctx = call.name, call.input, call.context
      tool = ToolRegistry.find(name)
      unless tool
        alog :warn, "unknown tool #{name}"
        return "Ошибка: неизвестный инструмент #{name}"
      end

      if tool.admin_only && @user.role != 'admin'
        messages = Settings.replies&.dig('admin_denied') rescue nil
        return messages&.sample || "Ошибка: недостаточно прав для #{name}"
      end
      fields = input.is_a?(Hash) ? input.fetch('routing', {}) : {}
      input = input.except('routing') if input.is_a?(Hash) && input.key?('routing')
      route = ToolRouting.parse(effective_ctx, @text, fields, tool: tool,
                                public_search: @compound_recall && name == 'google_search')
      return ToolRouting::INVALID unless route

      if tool.resolve_target
        input = tool.resolve_target.call(input, effective_ctx)
        return materialize_result(input) if input.is_a?(Agent::ToolResult)
      end
      if name == 'view_image' && input.is_a?(Hash) && @pixel_source_ids.include?(input['message_id'].to_i)
        return 'Это изображение уже передано модели. Используй его без повторной загрузки.'
      end
      if name == 'google_search' && input['media_type'] == 'photo' && compound_photo_search_edit? && !route.image_show_results
        return 'Для генерации ищи референсы через google_search с media_type=reference. Отправляй найденные фото отдельно только по просьбе пользователя.'
      end
      call.tool = tool
      call.route = route
      call.input = input
      nil
    end

    def prepare_media(call)
      name, input, effective_ctx = call.name, call.input, call.context
      route, same_batch = call.route, call.same_batch
      if name == 'generate_video'
        if same_batch && input['source_message_ids'].present? && (@batch_history_photo_lookup || @batch_history_video_lookup)
          return 'Сначала посмотри результаты поиска в истории. Затем передай ID выбранных источников.'
        end
        request = [route.source&.fetch('msg', nil), @text].compact.join("\n")
        model = video_model(request, input, route)
        mode = video_source_mode(request, input)
        if mode && mode != input['mode']
          @video_mode_retry = "Повтори generate_video с mode=#{mode}. Сохрани запрошенные исходники."
          return @video_mode_retry
        end
        if input['mode'] == 'reference' && input.fetch('model', VideoGen::DEFAULT_MODEL) != model
          @video_mode_retry = "Повтори generate_video с model=#{model}. Сохрани исходники и укажи их в запросе в формате этой модели."
          return @video_mode_retry
        end
        @video_mode_retry = nil
        input = input.merge('model' => model)
      end
      if name == 'generate_image'
        @image_step_proposed = true
        @image_text_deliverable = true if route.also_reply
        source = route.source
        if source && source['role'] == 'user' && source.dig('who', 'uid') == @user.uid &&
           source['msg'].present? && (image_operation(input, effective_ctx) == 'edit' ||
                                    ImageGen::EditIntent.requested?(source['msg']))
          if !@photo_source_present && @explicit_photo_ids.empty?
            original_photo = ToolRouting.linked_replies(@tool_ctx).find do |row|
              row['id'] == source['reply_to'] && row['photo'] == true
            end
            if original_photo
              unless Array(input['source_message_ids']).all? { |id| id == original_photo['id'] }
                @route_rejected = true
                return "Для повторной правки используй исходное фото ##{original_photo.fetch('id')}."
              end
              input = input.merge('source_message_ids' => [original_photo['id']], 'edit_source' => true)
            end
          end
          effective_ctx = effective_ctx.merge(request_text: "#{source['msg']}\n#{@text}", adopted_image_origin: source['id'])
        end
        if image_operation(input, effective_ctx) == 'edit' && input['edit_source'] == true &&
           !effective_ctx[:photo_source_present] && !effective_ctx[:image] && input['source_message_ids'].blank? &&
           input['reference_ids'].blank? && !compound_photo_search_edit? && !@history_photo_request &&
           !@tool_ctx[:reply_to_message_id] && !ImageGen::EditIntent.requested?(@text)
          @route_rejected = true
          @image_mode_errors += 1
          return 'Для новой иллюстрации вызови generate_image без edit_source.'
        end
      end
      scope = dependency_scope(name, route)
      return 'Укажи, какой из запрошенных результатов создаёт этот вызов.' unless scope
      return @dependent_action_receipts.fetch(scope) if @dependent_action_receipts.key?(scope)

      if name == 'generate_image'
        history_ids = Array(input['source_message_ids']).map(&:to_i)
        if same_batch && history_ids.any? && (@batch_history_photo_lookup || @pending_image_source_ids.intersect?(history_ids))
          return 'Сначала посмотри результаты поиска или просмотра в истории чата. Затем передай ID выбранных фото.'
        end
        if local_photo_lookup? && ImageGen::EditIntent.find_photo_then_edit?(@text) && history_ids.empty? && !effective_ctx[:photo_source_present]
          return 'Сначала выбери фото из этой темы и передай его ID в source_message_ids.'
        end
        needs_references = @pending_image_references.include?(scope) ||
          (scope.length == 1 && compound_photo_search_edit?) || input['reference_ids'].present?
        if needs_references
          @pending_image_references << scope
          refs = selected_image_references(input['reference_ids'])
          if (same_batch && @batch_reference_read) || !refs
            return 'Сначала получи нужные референсы через google_search с media_type=reference. Затем передай их reference_ids в generate_image.'
          end
          return IMAGE_REFERENCE_MISSING unless (key = image_reference_key(scope))

          @pending_image_references.delete(scope)
          @resolved_image_references << scope
          message_ids = refs.filter_map { |ref| ref[:message_id] }
          unless referenced_attached_photo?
            effective_ctx = effective_ctx.merge(image: nil, photo_source_present: false, photo_source_message_id: nil)
          end
          effective_ctx = effective_ctx.merge(image_reference_key: key, reference_images: refs.filter_map { |ref| ref[:image] },
                                               reference_message_ids: message_ids, required_reference_count: refs.size)
          input = input.merge('edit_source' => true, 'source_message_ids' => (Array(input['source_message_ids']) + message_ids).uniq)
        elsif image_operation(input, effective_ctx) == 'edit' && replying_to_searched_photo?(effective_ctx)
          effective_ctx = effective_ctx.merge(image_reference_key: image_reference_key(scope), required_reference_count: 1,
                                               reference_message_ids: [@tool_ctx[:photo_source_message_id]])
        end
      end
      call.scope = scope
      call.input = input
      call.context = effective_ctx
      nil
    end

    def verify_prerequisite(call)
      route, scope, tool = call.route, call.scope, call.tool
      if ReadDependencies::KINDS.key?(route.prerequisite)
        @action_prerequisites[scope] ||= {
          kind: route.prerequisite, request: dependency_instruction(route, scope), condition: route.lookup_condition
        }
      end
      if (dependency = @action_prerequisites[scope])
        prerequisite = dependency.fetch(:kind)
        @pending_prerequisites[scope] = prerequisite
        if call.same_batch && @batch_read_kinds.intersect?(ReadDependencies::KINDS.fetch(prerequisite))
          return 'Действие ещё не выполнено. Используй результаты нужного поиска или чтения и повтори только этот вызов.'
        end
        consumed = call.input.slice(*(tool.evidence_arguments || tool.parameters.keys.map(&:to_s)))
        consumed = consumed.merge('condition' => dependency[:condition]) if dependency[:condition]
        citations = @read_dependencies.verify(prerequisite, dependency.fetch(:request), tool.name, consumed) do |payload, instruction|
          seconds = prerequisite == 'read' ? 25 : 50
          Timeout.timeout(seconds) do
            new_gpt([{ role: 'user', content: payload }], instruction, extended_thinking: false).call
          end
        end
        return [ReadDependencies::RETRY, @read_dependencies.missing].compact.join("\n") unless citations

        cited_sources = citations.map { |citation| citation.fetch('source') }
        cited_recalls = @inline_recall_results.select { |_, _, _, source| cited_sources.include?(source) }
        return ReadDependencies::RETRY if cited_recalls.any? { |request, raw, original, _| HindsightMemory.render(request, raw) != original }

        fact_refs = cited_recalls.flat_map { |_, raw, _, _| raw.fetch('sources') }.uniq
        found_refs = @fact_lookup_refs.values_at(*cited_sources).compact.flatten(1).uniq
        return ReadDependencies::RETRY if found_refs.any? && !HindsightMemory.live_source_rows(@chat_id, found_refs)

        fact_refs = (fact_refs + found_refs).uniq
        call.context = call.context.merge(verified_sources: citations, verified_kind: prerequisite,
                                            verified_request: dependency.fetch(:request), verified_fact_refs: fact_refs.presence)
        @pending_prerequisites.delete(scope)
      end
      nil
    end

    def bind_outputs(call)
      name, input, effective_ctx = call.name, call.input, call.context
      scope, route = call.scope, call.route
      if name == 'google_search'
        input = input.merge('query' => route.public_query) if route.public_query
        return 'Поисковый запрос пуст или слишком длинный.' unless input.is_a?(Hash) && valid_search_query?(input['query'])
        if input['media_type'] == 'text' && factual_search_required?
          query = input['query'].to_s.strip.downcase.gsub(/\s+/, ' ')
          limit = @pending_prerequisites.values.any? { |kind| kind != 'read' } ? 3 : 2
          if query.empty? || @text_search_queries.size >= limit || @text_search_queries.include?(query)
            return 'Поисковый лимит исчерпан или запрос повторяется; сообщи, что проверить не удалось.'
          end
          @text_search_queries << query
        end
        if route.single_public_statistic && @user_initiated && !@compound_recall && @pending_prerequisites.empty?
          @single_public_statistic = true
          @statistic_search_this_iteration = true
        end
      end
      if name == 'google_search' && %w[photo gif reference].include?(input['media_type'])
        media_key = [input['media_type'], input['query'].strip.downcase.gsub(/\s+/, ' ')]
        # A visible send may already have succeeded even when its receipt was lost.
        media_key << input.fetch('reference_count', 1) if input['media_type'] == 'reference'
        return @media_search_results[media_key] if @media_search_results.key?(media_key)
      end
      if name == 'google_search'
        case input['media_type']
        when 'reference'
          return IMAGE_REFERENCE_MISSING if @search_photo_display_failed
          @reference_deadline ||= WebSearch.now + WebSearch::MAX_IMAGE_REFERENCE_SECONDS
          @batch_reference_read = true
          images = @search_image_references.values.filter_map { |ref| ref[:image] }
          effective_ctx = effective_ctx.merge(record_image_references: method(:record_image_references),
            reference_deadline: @reference_deadline, reference_slots: WebSearch::MAX_IMAGE_REFERENCES - @search_image_references.size,
            reference_bytes: WebSearch::PublicFetch::MAX_IMAGE_BYTES - images.sum { |ref| ref.fetch(:byte_size) },
            reference_digests: images.map { |ref| ref.fetch(:digest) })
        when 'photo'
          if compound_photo_search_edit?
            @batch_reference_read = true
            @search_photo_display_failed = true
            effective_ctx = effective_ctx.merge(record_search_photo_ids: method(:record_search_photo_ids))
          end
        end
      end
      multiple_outputs = scope.length > 1
      if name == 'generate_video' && scope.length > 1
        _, origin, span = scope
        effective_ctx = effective_ctx.merge(video_output: [origin || 0, span.begin, span.end])
        @video_batch_only = !route.also_reply && @video_batch_only != false
        @action_deliverables.fetch(name).each do |location|
          source_id, range = location
          next if source_id && source_id != route.source&.fetch('id')

          text = source_id ? route.source.fetch('msg') : @text
          @video_output_labels[location] ||= text[range].to_s.squish.truncate(80)
        end
      end
      if name == 'compose_song' && @user_initiated
        revision = SongRevision.lookup(@tool_ctx, @text)
        source = route.source
        effective_ctx = effective_ctx.merge(song_revision: revision, request_text: source ? source.fetch('msg') : @text,
          song_brief_id: (source&.fetch('id') || @message_id unless multiple_outputs))
        @single_song = !route.also_reply && !multiple_outputs
      end

      if name == 'generate_image'
        cache_key = image_effective_cache_key(input, effective_ctx)
        cache_key = [cache_key, scope] if scope.length > 1
      end
      if cache_key && @image_call_cache.key?(cache_key)
        return @image_call_cache[cache_key]
      end
      call.input = input
      call.context = effective_ctx
      call.media_key = media_key
      call.cache_key = cache_key
      nil
    end

    def invoke_handler(call)
      name, input, effective_ctx, tool = call.name, call.input, call.context, call.tool
      native_read = @user_initiated && name == 'knowledge_search' && HindsightMemory.fact_search?(@chat_id)
      @pages_attempted << input['url'] if name == 'fetch_page'
      @batch_history_photo_lookup = true if name == 'load_messages' && input['photos_only'] == true
      effective_ctx = effective_ctx.merge(native_only: true) if native_read
      if name == 'knowledge_search' && HindsightMemory.fact_search?(@chat_id)
        effective_ctx = effective_ctx.merge(record_fact_search: ->(refs) { @fact_lookup_refs["#{name} #{input.to_json}"] = refs })
      end
      @batch_history_video_lookup = true if name == 'load_messages' && input['videos_only'] == true
      if name == 'fetch_page' || (name == 'google_search' && input['media_type'] == 'text')
        @batch_read_kinds.add(:web)
      elsif %i[read external_read].include?(tool.effect) || HindsightMemory::TOOLS.include?(name)
        @batch_read_kinds.add(:read)
      end
      with_tool_progress(tool.name) do
        interrupt_for_correction!
        tool.handler.call(input, effective_ctx)
      end
    end

    def record_read_result(call, result)
      name, input, tool = call.name, call.input, call.tool
      @read_dependencies.record(:read, "#{name} #{input.to_json}", result) if %i[read external_read].include?(tool.effect) &&
        !%w[google_search fetch_page calculate].include?(name) && result.is_a?(String) &&
        (name != 'load_messages' || result.start_with?('[{')) && !ParallelReads.failed?(name, result)
      key = [name, input]
      if @parallel_evidence.key?(key)
        @parallel_evidence[key] = ParallelReads::Outcome.new(result, nil, ParallelReads.failed?(name, result))
      end
      if name == 'fetch_page' && input['url'] == preferred_page_url
        @failed_direct_page = result == WebSearch::PAGE_UNAVAILABLE || Agent::ErrorReporter.tool_error_result?(result)
      end
      record_weather_evidence(input, result) if name.to_s == 'weather'
      local_intent = case name.to_s
      when 'radio_current_track' then /(?:сейчас\s+игра|играет|в\s+эфир|что\s+звучит|playing\s+now|current\s+track)/i
      when 'radio_history' then /(?:истори\S*\s+(?:радио|эфир|трек|песен)|играло|звучало|radio\s+history|played\s+tracks)/i
      when 'radio_listeners' then /(?:слушател|сколько\s+слуша|listeners)/i
      when 'radio_search', 'radio_request' then /(?:трек|песн|музык|библиотек|track|song|music|library)/i
      end
      @local_radio_resolved = true if local_intent && @text.to_s.match?(local_intent)
    end

    def record_action_result(call, result)
      name, input, route, scope = call.name, call.input, call.route, call.scope
      multiple_outputs = scope.length > 1
      citations = call.context[:verified_sources]
      if result.is_a?(Agent::ToolResult) && result.action?
        @last_action_tool = name
        @grounded_single_artifact = !route.also_reply && !multiple_outputs && citations.present? && result.action_status == 'queued' &&
          %w[compose_song generate_image].include?(name) && !(name == 'generate_image' && compound_image_reply?)
      end
      if name == 'task_status' && result.is_a?(Agent::ToolResult) && result.action?
        expected = task_status_request_args
        @last_status_display = expected && expected['task_id'] == input['task_id'] ? result.display_text : nil
      end
      @current_view_id = name == 'view_image' ? input['message_id'].to_i : nil
      if name == 'view_image'
        @unavailable_view = true if !result.is_a?(Agent::ToolResult) || !result.image?
      end
      materialized = materialize_result(result)
      if name == 'generate_video' && result.is_a?(Agent::ToolResult) && result.action?
        @video_results[scope] = result
        if !multiple_outputs && result.task_id && %w[queued sent].include?(result.action_status)
          @video_receipt = materialized
        end
      end
      if !%w[generate_video task_status].include?(name) && result.is_a?(Agent::ToolResult) && result.action?
        @video_batch_only = false
      end
      # A retry cannot promote a single accepted song into a new variant batch.
      song = %w[compose_song cover_audio add_vocals].include?(name)
      if (song || multiple_outputs || citations.present?) && result.is_a?(Agent::ToolResult) &&
         result.action? && %w[queued sent].include?(result.action_status)
        @dependent_action_receipts[scope] = materialized
      end
      if name == 'generate_image' && result.is_a?(Agent::ToolResult) && result.action_status == 'queued' &&
         (receipt = trusted_simple_acknowledgement)
        @compound_image_receipts |= [receipt]
        @compound_image_acknowledgement = receipt if compound_image_reply? && !multiple_outputs
      end
      @current_view_id = nil
      record_task_status_evidence(materialized) if name == 'task_status'
      @last_status_result = materialized if name == 'task_status'
      materialized
    end

    def format_tool_result(call, materialized)
      name, input, route = call.name, call.input, call.route
      if name == 'load_messages'
        if materialized.length <= MAX_HISTORY_RESULT_LENGTH
          @loaded_quote_rows.concat(quote_history_rows(materialized)) if local_search_only?
          materialized
        elsif input['count'].to_i == 1
          'Сообщение слишком велико. Текст не прочитан.'
        else
          'Окно истории слишком велико. Сообщения не прочитаны. Повтори load_messages с меньшим count.'
        end
      elsif name == 'fetch_page'
        materialized.first(16_000)
      elsif route.single_public_statistic
        statistic_search_output(materialized, @statistic_discovery_rows)
      else
        truncate(materialized)
      end
    end
  end
end
