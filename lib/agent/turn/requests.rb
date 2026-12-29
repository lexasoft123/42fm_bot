module Agent
  class Turn
    private

    # Heuristic for the "described an image as text instead of calling
    # generate_image" failure mode (mostly Grok). Triggers only when 🎨
    # starts a paragraph (line start, possibly indented) and is followed by
    # ≥80 chars on the same paragraph — short inline uses
    # ("я нарисовал 🎨 кошку"), even with long trailing text on the same
    # line, don't match because they aren't paragraph-anchored.
    HALLUCINATED_IMAGE_CAPTION = /(?:\A|\n)\s*🎨.{80,}/m
    def image_safety_refusal?(text)
      text.to_s.match?(/(?:не могу|не стану|не буду|отказываюсь|cannot|can't|won't|unable to).{0,120}(?:помочь|созда|генерир|нарис|рисов|измен|правк|выполн|help|create|generat|draw|edit|comply)/i)
    end

    def image_provider_refusal?(raw, stop)
      return true if %w[content_filter content_policy_violation refusal].include?(stop.to_s)
      return Array(raw['content']).any? { |block| block.is_a?(Hash) && block['type'] == 'refusal' } if anthropic?

      !raw.dig('choices', 0, 'message', 'refusal').to_s.strip.empty?
    end

    def hallucinated_image_caption?(text)
      return false if text.nil? || text.empty?
      text.match?(HALLUCINATED_IMAGE_CAPTION)
    end

    # The user gave an explicit imperative draw/edit directive but the turn
    # ended without ever calling generate_image — i.e. the agent promised in
    # text ("ща нарисую/сделаю") instead of acting (prod silent-failure mode).
    # Cyrillic-stem match (Ruby \b is ASCII-only, so match stems directly):
    # на/до/от/пере/под/за/с + рисуй(те), or bare рисуй(те). Deliberately NOT
    # сгенерируй — too generic ("сгенерируй пароль/текст/идею" isn't an image).
    # Gated to real user turns (@user_initiated): the agent-event path echoes
    # the original request into @text and must not re-trigger image-gen.
    DRAW_DIRECTIVE = /(?:на|до|от|пере|под|за|с)?рису(?:й|йте)/i
    # A description of a command can contain the same verbs as a real edit.
    TEXT_ONLY_REQUEST = /\A\s*(?:(?:бот|пожалуйста|please)[,\s]+)*(?:переведи(?:те)?|объясни(?:те)?|что значит|как (?:сказать|перевести|переводится)|что означает|translate|explain|what does|how (?:(?:do|would) you|to) (?:say|translate))\b/i

    def image_request_unanswered?
      return false unless @user_initiated
      return false if existing_photo_lookup?
      return false if @text.nil? || @text.empty?
      draw_requested? || direct_image_edit_request?
    end

    def direct_image_edit_request?
      return false if routing_text.match?(TEXT_ONLY_REQUEST)

      @user_initiated && !existing_photo_lookup? &&
        (((@photo_source_present || @explicit_photo_ids.any?) &&
          (ImageGen::EditIntent.requested?(@text) || ImageGen::EditIntent.use_reference?(@text))) ||
          (ImageGen::EditIntent.text_change?(@text) &&
            (ImageGen::EditIntent.source_required?(@text) || !!ImageGen::EditSource.implicit_message_id(@tool_ctx, @text))))
    end

    def draw_requested?
      return false if routing_text.match?(TEXT_ONLY_REQUEST)

      prose = routing_text.gsub(/```.*?```|`[^`]*`|«[^»]*»|"[^"]*"/m, ' ')
      prose = prose.gsub(/(?:не|без|don't|do not)\s+(?:#{DRAW_DIRECTIVE})/i, ' ')
      prose.match?(DRAW_DIRECTIVE)
    end

    def dispatch_direct_image_edit
      dispatch_direct_image_request(force_edit: true)
    end

    def dispatch_direct_image_request(force_edit: false)
      if @photo_source_present && !source_image_available? && !@tool_ctx[:photo_source_message_id] && !photo_lookup_requested?
        @route_rejected = true
        return 'Не удалось загрузить исходное фото. Пришли его ещё раз.'
      end
      args = { 'prompt' => @text, 'edit_source' => true }
      args.delete('edit_source') unless force_edit || source_image_available? || @photo_source_present
      model = ImageGen::Catalog.requested_key(@text)
      args['model'] = model if model
      mode = args['edit_source'] ? 'image-edit' : 'image-generation'
      alog :warn, "direct #{mode} fallback: model returned no tool call; " \
                  "dispatching generate_image#{model ? " model=#{model}" : ''}"
      execute_tool('generate_image', args, native: true)
    end

    def source_image_available?
      @image.is_a?(Hash) && @image[:data]
    end

    def direct_image_error_nudge(result)
      "Прямая попытка вызвать generate_image завершилась ошибкой: #{result}. " \
        'Учти эту ошибку и дай пользователю нормальный ответ или выбери другой доступный подход.'
    end

    def image_call_nudge_text
      'Похоже, надо нарисовать/дорисовать картинку, но ты не вызвал инструмент ' \
      'generate_image (только описал словами или пообещал). Сейчас вызови generate_image ' \
      'с подходящим request — без описания в тексте и без 🎨-префикса; если правишь ' \
      'присланное фото, добавь edit_source. Картинку отрисует сам инструмент.'
    end

    def build_image_call_nudge
      msg = image_call_nudge_text
      if anthropic?
        { role: 'user', content: [{ type: 'text', text: msg }] }
      else
        { role: 'user', content: msg }
      end
    end

    # Returns task_status arguments only for an explicit lifecycle question in
    # the current request. Quoted/code/example/history fragments are excluded;
    # ordinary uses of "status" or "готово" without a background-task subject
    # do not qualify. Multiple IDs are ambiguous and deliberately do nothing.
    SHORT_STATUS_QUESTION = /\A(?:(?:бот|заебал)[,.! ]+)?(?:ну )?(?:и где|что за ошибка|почему ошибка)\s*[?!.]*\z/i

    def task_status_request_args
      return unless @user_initiated && @tools_enabled && Agent::ToolRegistry.find('task_status')

      return if image_content_question?

      value = status_request_prose(routing_text)
      return if value.empty?
      # The station playlist also has a queue. Its entries aren't generation jobs.
      if value.match?(/(?:трек|песн|track|song)/i) && !value.match?(/задач|генераци|(?:task|job)\b/i)
        return if value.match?(/(?:из|в)\s+очеред[ьи]|(?:from|to)\s+the\s+queue/i) &&
                  value.match?(/(?:удали|убери|поставь|включи|добавь|remove|play|add)/i)
      end
      if value.match?(SHORT_STATUS_QUESTION)
        id = replied_task_id
        return { 'task_id' => id } if id
        return {} if @tool_ctx[:private_chat]
      end
      if value.strip.match?(/\A(?:готово|готова|уже готово|что там|ну что|статус|ready|done)\s*[?!]*\z/i)
        id = replied_task_id
        return { 'task_id' => id } if id
      end
      return if value.match?(/(?:\b(?:example|quote|quoted|translate|git|http)\b|пример|цитат|перевед|что\s+значит|объясни|в\s+истори|из\s+истори|history\s+(?:says|said)|previous\s+message)/i)

      subject = /(?:задач|генераци|картинк|изображени|видео|песн|трек|кавер|аудио)\w*|\b(?:task|job|generation|image|video|song|track|cover|audio)\b/i
      explicit_status = /(?:статус|состоян|прогресс|выполня|обрабаты|достав|что\s+(?:там\s+)?с|(?:как|где)\s+(?:там\s+)?(?:задач|генераци|картинк|изображени|видео|песн|трек|кавер|аудио)|\b(?:status|state|progress|queued|running|processing|delivered)\b|\b(?:how|where)\s+is\b|\bwhat(?:'s|\s+is)\s+happening\s+with\b)/i
      completion = /(?:готов|заверш|сделан|закончен|упал|ошибк)\w*|\b(?:done|ready|finished|complete|failed)\b/i
      request_frame = /\?|(?:^|\s)(?:проверь|скажи|покажи|узнай|что|как|какие|где|есть\s+ли|готова?\s+ли)\b|\b(?:check|show|tell|is|are|was|were|what|how|where)\b/i
      # Keep scene details and model names out of a separate status question.
      creation = /#{DRAW_DIRECTIVE}|(?:сгенерируй|создай|draw|generate|create)\b/i
      parts = value.split(/[\n;]+|(?<=[.!?])\s+/)
      if value.match?(creation)
        parts = parts.flat_map { |part| part.split(/,\s*|\s+(?:и|затем|and|then)\s+/i) }.select do |part|
          !part.match?(creation) && (part.match?(request_frame) || part.match?(/\A\s*(?:какой статус|статус|прогресс|status|progress)\b/i))
        end
      end
      return unless parts.any? do |part|
        part.match?(subject) && (part.match?(explicit_status) || part.match?(/\A\s*(?:очередь задач|список задач|последние задачи)/i) ||
          ((part.match?(completion) || part.match?(/очеред/i)) && part.match?(request_frame)))
      end

      ids = value.scan(/(?:задач[[:alpha:]]*|task)\s*#?\s*(\d+)|#\s*(\d+)/i)
                 .flatten.compact.map(&:to_i).select(&:positive?).uniq
      return if ids.length > 1
      ids.empty? ? {} : { 'task_id' => ids.first }
    end

    def replied_task_id
      reply_id = @tool_ctx[:reply_to_message_id]
      return unless reply_id
      scope = Message.where(chat_id: @chat_id, message_id: reply_id, role: 'bot')
      scope = scope.where(message_thread_id: @tool_ctx[:forum_thread_id]) if @tool_ctx[:forum_chat] || @tool_ctx[:forum_thread_id]
      bodies = scope.limit(2).pluck(:body)
      return unless bodies.one?
      ids = bodies.first.to_s.scan(/(?:задач[аеиу]?|task|^Картинка(?= #\d+ · ))\s*#\s*(\d+)/i).flatten.map(&:to_i).select(&:positive?).uniq
      ids.one? ? ids.first : nil
    rescue => e
      alog :warn, "reply task lookup failed: #{e.class}"
      nil
    end

    def status_request_prose(text)
      text.to_s
          .gsub(/```.*?```/m, ' ')
          .gsub(/`[^`]*`/, ' ')
          .gsub(/«[^»]*»|“[^”]*”|"[^"]*"|'[^']*'/m, ' ')
          .lines.reject { |line| line.match?(/^\s*>/) }.join(' ').strip
    end

    def status_only_request?
      return true if @user_initiated && routing_text.strip.match?(SHORT_STATUS_QUESTION)
      task_status_request_args && request_clauses.size == 1 && !draw_requested? && !ImageGen::EditIntent.requested?(@text) &&
        !@text.to_s.match?(/(?:\s|\A)(?:и|затем|потом|также|and|then|пришли|поставь|включи)(?:\s|\z)/i)
    end

    def build_watchdog_call(name, call_id, args)
      if anthropic?
        { role: 'assistant', content: [{ type: 'tool_use', id: call_id, name: name, input: args }] }
      else
        { role: 'assistant', content: nil, tool_calls: [{ id: call_id, type: 'function',
          function: { name: name, arguments: JSON.generate(args) } }] }
      end
    end

    # Add a synthetic user instruction without an assistant turn in between.
    # Anthropic forbids two consecutive user turns, so there the text is
    # merged into the last user message (initial request or tool_result turn);
    # openai-compat accepts a fresh user turn after user/tool messages.
    def append_user_nudge(messages, text)
      last = messages.last
      if anthropic? && last && (last[:role] || last['role']) == 'user'
        content = last[:content]
        blocks = content.is_a?(String) ? [{ type: 'text', text: content }] : Array(content)
        last[:content] = blocks + [{ type: 'text', text: text }]
      elsif anthropic?
        messages << { role: 'user', content: [{ type: 'text', text: text }] }
      else
        messages << { role: 'user', content: text }
      end
    end
  end
end
