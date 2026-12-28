module Agent
  class Turn
    private

    def image_source_overflow?(input)
      args = input.is_a?(Hash) ? input : {}
      raw = Array(args['source_message_ids'])
      max = ImageGen::Catalog::MAX_SOURCE_CANDIDATES
      return true if raw.size > max || @explicit_photo_ids.size > max
      photo_present = @tool_ctx[:photo_source_present] || @tool_ctx[:image].is_a?(Hash)
      edit = !!args['edit_source'] || (photo_present && ImageGen::EditIntent.requested?(@text)) || @explicit_photo_ids.any?
      inline = edit && @tool_ctx[:image].is_a?(Hash) && !@tool_ctx[:image][:data].to_s.empty?
      return true if raw.size + (inline ? 1 : 0) > max
      return true if @explicit_photo_ids.size + (inline && referenced_attached_photo? ? 1 : 0) > max
      inline_id = @tool_ctx[:photo_source_message_id].to_i
      if edit && !inline && photo_present && inline_id.positive? && (@explicit_photo_ids.empty? || referenced_attached_photo?)
        ids = @explicit_photo_ids.any? ? @explicit_photo_ids : raw.filter_map { |id| id.to_i if id.respond_to?(:to_i) }.select(&:positive?).uniq
        return true if ids.size + (ids.include?(inline_id) ? 0 : 1) > max
      end
      false
    end

    # Match the image tool's effective request rather than model-authored
    # prompt prose. Keep source order and model distinctions: collapsing two
    # different jobs is worse than a conservative cache miss.
    def image_effective_cache_key(input, ctx)
      args = input.is_a?(Hash) ? input : {}
      request = ctx[:user_initiated] && !ctx[:request_text].to_s.empty? ? ctx[:request_text].to_s : args['prompt'].to_s
      photo_present = ctx[:photo_source_present] || ctx[:image].is_a?(Hash)
      edit_requested = ImageGen::EditIntent.edit_requested?(args, request: request, photo_present: photo_present)
      inline = edit_requested && ctx[:image].is_a?(Hash) && !ctx[:image][:data].to_s.empty? ? ctx[:image] : nil
      inline_id = ctx[:photo_source_message_id].to_i
      raw_sources = Array(args['source_message_ids'])
      ids = raw_sources.map(&:to_i).select(&:positive?).uniq
      ids.delete(inline_id) if inline && inline_id.positive?
      ids.unshift(inline_id) if edit_requested && !inline && photo_present && inline_id.positive? && !ids.include?(inline_id)
      if edit_requested && !photo_present && ids.empty?
        inferred_id = ImageGen::EditSource.implicit_message_id(ctx, request)
        ids << inferred_id if inferred_id
      end
      known_files = []
      if inline && inline_id.positive?
        scope = Message.where(chat_id: ctx[:chat_id], message_id: inline_id)
        scope = scope.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_chat] || ctx[:forum_thread_id]
        inline_file = scope.pick(:attachment_photo_file_id)
        known_files << inline_file unless inline_file.to_s.empty?
      end
      source_identities = []
      ids = ids.reject do |id|
        scope = Message.where(chat_id: ctx[:chat_id], message_id: id)
        scope = scope.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_chat] || ctx[:forum_thread_id]
        file_id = scope.pick(:attachment_photo_file_id)
        file_id = nil if file_id.to_s.empty?
        duplicate = file_id && known_files.include?(file_id)
        known_files << file_id if file_id
        source_identities << (file_id ? ['file', file_id] : ['message', id]) unless duplicate
        duplicate
      end
      requested = ImageGen::Catalog.requested_key(request)
      excluded = ImageGen::Catalog.excluded_keys(request)
      model = requested || ImageGen::Catalog.allowed_key(args['model'], excluded)
      edit_intended = edit_requested || ids.any?
      if model && edit_intended && !ImageGen::Catalog.edit_supported?(model) && !requested
        model = ImageGen::Catalog.capable_model_for(1, excluded: excluded)
      end
      canonical_json(request: request, model: model, requested_model: requested, excluded_models: excluded,
                     edit_intended: edit_intended, raw_over_limit: raw_sources.size + (inline ? 1 : 0) > ImageGen::Catalog::MAX_SOURCE_CANDIDATES,
                     inline_source_id: inline && inline_id.positive? ? inline_id : nil,
                     inline_digest: inline && Digest::SHA256.hexdigest(inline[:data].to_s),
                     inline_media_type: inline && inline[:media_type], source_identities: source_identities,
                     reference_ids: args['reference_ids'],
                     missing_inline_source: edit_requested && photo_present && !inline && !inline_id.positive?)
    end

    # Inject tool-fetched images (view_image) into the conversation so the
    # model can actually see them, then upgrade to the vision setting.
    # Image blocks use the Anthropic shape everywhere; GptMaster rewrites
    # them to OpenAI `image_url` at the wire for openai-compat providers.
    def inject_pending_images(messages)
      blocks = @pending_images.zip(@pending_image_source_ids).flat_map do |img, id|
        image = { type: 'image', source: { type: 'base64', media_type: img[:media_type], data: img[:data] } }
        id ? [{ type: 'text', text: "Фото из сообщения ##{id}:" }, image] : [image]
      end
      if anthropic?
        # Anthropic forbids two consecutive user turns — merge the image
        # blocks into the last tool_result user message instead (a user turn
        # may carry tool_result + image blocks together). Array() guards the
        # implicit invariant that messages.last is the array-content
        # tool_result turn the each-loop just appended — a string-content
        # message would otherwise raise on `+`.
        last = messages.last
        last[:content] = Array(last[:content]) + blocks
      else
        # openai: a fresh user turn after all tool messages is valid.
        messages << { role: 'user', content: blocks + [
          { type: 'text', text: 'Выше — картинк(и), загруженные через view_image. Рассмотри их и используй для ответа.' }
        ] }
      end
      upgrade_to_vision!(messages)
      @pixels_available = !blocks.empty?
      @pixel_source_ids.concat(@pending_image_source_ids.compact).uniq!
      @pending_images = []
      @pending_image_source_ids = []
    end

    # Switch the remaining iterations of this turn to the vision setting.
    # Only reachable when can_view_image? was true, which guarantees
    # agent_vision exists and shares api_type with the current setting —
    # so the accumulated messages stay wire-compatible and `tools` need no
    # rebuild. Provider-specific extension fields still differ within one
    # api_type: DeepSeek assistant messages carry `reasoning_content`,
    # which another openai-compat endpoint (grok) may reject on replay —
    # strip it.
    def upgrade_to_vision!(messages)
      return if @setting == 'agent_vision'
      messages.each { |m| m.delete('reasoning_content') if m.is_a?(Hash) }
      alog :info, "view_image: upgrading setting #{@setting} → agent_vision for the rest of the turn"
      @setting  = 'agent_vision'
      # No-op under can_view_image?'s same-api_type invariant, but keeps
      # @setting/@api_type from ever drifting if that invariant changes.
      @api_type = GptMaster.resolve_setting(@setting)[:api_type]
    end

    # Tools may return Agent::ToolResult for structured outcomes. Image
    # results queue their payload for inject_pending_images (checked FIRST —
    # an image result is never deferred, and falling through to the deferred
    # guard would silently drop the image). For deferred results, persist

    def image_content_question?
      return false unless @user_initiated && @photo_source_present &&
        @tool_ctx[:photo_source_message_id] && @tool_ctx[:reply_to_message_id] == @tool_ctx[:photo_source_message_id]
      return false if @explicit_photo_ids.any? || image_request_unanswered? || ImageGen::EditIntent.requested?(@text)
      return false if @text.to_s.match?(/статус|очеред|задач|готов[ао]? ли|достав|task|queue|status/i)
      return false if @text.to_s.match?(/где\s+(?:(?:моя|моё|мой|само|сама|сам|же|там)\s+)*(?:картинка|фото|изображение|файл|результат|ответ|песня|трек)\b/i)
      return false if @text.to_s.match?(/(?:картинка|фото|изображение|файл|результат|ответ|песня|трек)\s+где\b/i)
      @text.to_s.match?(/(?:\bгде\b[^?!]{1,70}\?|[[:alpha:]]+\s+где\s*\?|на (?:картинке|фото|изображении)|(?:чего|кого) (?:тут |здесь )?не хватает|(?:кого|что) (?:ты )?забыл|кого (?:тут |здесь )?нет|(?:где|видишь) (?:тут|здесь|там)|what.s missing|in (?:this|the) (?:image|picture))/i)
    end

    def visual_inspection_request?
      return false if routing_text.match?(TEXT_ONLY_REQUEST) && routing_text.match?(/:\s*\S/)

      @text.to_s.match?(/(?:что|кто|какой|какая|опиши|рассмотри|сравни|видишь|изображено|написано|прочита|распозна|надпис|текст|букв|ocr|transcri|read|what|describe|compare|see).{0,45}(?:фото|картин|изображен|photo|image)|(?:фото|картин|изображен|photo|image).{0,45}(?:что|кто|какой|опиши|сравни|видишь|прочита|распозна|надпис|текст|read|ocr|what|describe|compare)/i) || @text.to_s.strip.match?(/\A(?:что это|что здесь|что тут|опиши|what is this)\??\z/i) || (@photo_source_present && @text.to_s.match?(/\?|прочита|распозна|определи|классифицир|расшифруй|перепиши|проанализируй|сравни|transcrib|classify|compare|read/i))
    end

    def explicit_photo_message_ids
      prose = @text.to_s.gsub(/```.*?```|`[^`]*`|«[^»]*»|“[^”]*”|"[^"]*"/m, ' ')
      return [] unless prose.match?(/фото|картин|изображен|photo|image/i)
      list = '#?\s*\d+(?:\s*(?:,|и|and)\s*#?\s*\d+)*'
      ids = prose.scan(/(?:сообщени[[:alpha:]]*|messages?)\s*(#{list})/i).flatten.flat_map { |group| group.scan(/\d+/) }
      ids += prose.scan(/(?:фотографи[[:alpha:]]*|фото|картинк[[:alpha:]]*|изображени[[:alpha:]]*|photo|image)\s*(\#\s*\d+(?:\s*(?:,|и|and)\s*#?\s*\d+)*)/i).flatten.flat_map { |group| group.scan(/\d+/) }
      ids.map(&:to_i).select(&:positive?).uniq
    end

    def photo_lookup_requested?
      return false if @local_chat_lookup || local_photo_lookup?

      return false if explicit_photo_message_ids.any?
      @user_initiated && @text.to_s.match?(/(?:найди|поищи|погугли|ищи|find|search|google).{0,80}#{PHOTO_MEDIA_TERM}|\A\s*(?:фото|photos?)\s+\S/i)
    end

    def compound_photo_search_edit?
      @user_initiated && !@local_chat_lookup && !local_photo_lookup? && @explicit_photo_ids.empty? &&
        ImageGen::EditIntent.find_photo_then_edit?(@text)
    end

    def local_photo_lookup?
      return false unless @history_photo_request

      prose = ImageGen::EditIntent.unquoted_prose(@text).gsub(ChatContext::LocalLookup::NEGATED_WEB_SOURCE, '')
      prose.split(ChatContext::LocalLookup::NEXT_DIRECTIVE).none? do |clause|
        clause.match?(/#{EXPLICIT_WEB_SEARCH}|#{ChatContext::LocalLookup::WEB_SOURCE}/i) &&
          clause.match?(/#{ChatContext::LocalLookup::PHOTO_HISTORY_MEDIA}|референс|references?/i)
      end
    end

    def selected_image_references(ids)
      return if @search_photo_display_failed
      return unless ids.is_a?(Array) && ids.size.between?(1, WebSearch::MAX_IMAGE_REFERENCES) && ids.uniq == ids

      refs = ids.map { |id| @search_image_references[id] }
      refs if refs.all? { |ref| ref && (Array(ref[:required_ids]) - ids).empty? }
    end

    def record_image_references(images)
      ids = register_image_references(images.map { |img| { image: img } })
      ids.each { |id| @search_image_references.fetch(id)[:required_ids] = ids }
      ids
    end

    def record_search_photo_ids(ids)
      scope = Message.where(chat_id: @chat_id, role: 'bot', message_id: ids)
      if @tool_ctx[:forum_chat] || @tool_ctx[:forum_thread_id]
        scope = scope.where(message_thread_id: @tool_ctx[:forum_thread_id])
      end
      available = scope.where.not(attachment_photo_file_id: [nil, '']).pluck(:message_id)
      return [] unless (ids - available).empty?

      registered = register_image_references(ids.map { |id| { message_id: id } })
      @search_photo_display_failed = false if registered.any?
      registered
    end

    def register_image_references(refs)
      return [] if refs.empty? || @search_image_references.size + refs.size > WebSearch::MAX_IMAGE_REFERENCES

      refs.map do |ref|
        id = "ref-#{@search_image_references.size + 1}"
        @search_image_references[id] = ref
        id
      end
    end

    def image_reference_key(scope)
      return unless @user_initiated && @message_id.to_i.positive?

      _, origin, span = scope
      span ? "#{@message_id}:#{origin || @message_id}:#{span.begin}:#{span.end}" : @message_id.to_s
    end

    def replying_to_searched_photo?(context)
      id = context[:reply_to_message_id]
      return false unless id && context[:photo_source_present] && context[:photo_source_message_id] == id

      scope = Message.where(chat_id: @chat_id, role: 'bot', message_id: id)
      if @tool_ctx[:forum_chat] || @tool_ctx[:forum_thread_id]
        scope = scope.where(message_thread_id: @tool_ctx[:forum_thread_id])
      end
      scope.where.not(attachment_photo_file_id: [nil, '']).pick(:body).to_s.start_with?('[Поиск фото]', '[Google фото:')
    end

    def referenced_attached_photo?
      return false unless @photo_source_present

      modifier = /прикрепл[[:alpha:]]*|приложенн[[:alpha:]]*|текущ[[:alpha:]]*|attached|current/i
      prose = ImageGen::EditIntent.unquoted_prose(@text)
      prose.match?(/(?<![[:alpha:]])(?:(?:эт(?:о|у|ом|ой|ого|ому)|this)\s+(?:#{modifier}\s+)?|#{modifier}\s+)#{PHOTO_MEDIA_TERM}/i)
    end

    def attachment_only_edit?
      return false if @history_photo_request
      return false unless @user_initiated && @photo_source_present && @explicit_photo_ids.empty? && ImageGen::EditIntent.requested?(@text)
      return false if @text.to_s.match?(/(?:объедин|соедин|совмест|смеша|вместе|друг[а-я]*\s+(?:фото|картин)|истори|раньше|ещ[её]\s+(?:фото|картин)|combine|merge|another\s+(?:photo|image))/i)
      true
    end

    def photo_lookup_subject
      photo_subject_tokens(photo_lookup_subject_text).presence
    end

    def photo_lookup_subject_text
      source = @text.to_s
      subject = photo_subject_fragment(source)
      tokens = photo_subject_tokens(subject)
      if tokens.empty? && @tool_ctx[:reply_to_message_id]
        reply = proof_reply&.fetch('msg', nil)
        subject = photo_subject_fragment(reply.to_s)
        tokens = photo_subject_tokens(subject)
      end
      subject.strip unless tokens.empty?
    rescue JSON::ParserError
      nil
    end

    def photo_subject_fragment(source)
      match = source.match(PHOTO_MEDIA_TERM)
      return '' unless match
      after = source[match.end(0)..].to_s.split(/\s*(?:[;.!?]|,\s*(?=(?:не\s+|don't\s+|do\s+not\s+|нарис|дорис|перерис|добав|убер|измен|передел|отредактир|замен|созда|сгенерир|draw|edit|add|change|generate|create))|\s+(?:(?:и|а\s+потом|затем|then|and)\s+(?=(?:нарис|дорис|перерис|добав|убер|измен|передел|отредактир|замен|созда|сгенерир|draw|edit|add|change))|не\s+))/i).first.to_s
      after = after.split(/\s*(?:[,;]\s*|\s+(?:и|and|затем|then)\s+)(?=(?:проверь|рас?скажи|скажи|ответь|tell\s+me|verify)\s|#{PHOTO_FACT_PROMPT}|#{SEARCH_FOLLOWUP_ACTION})/i).first.to_s
      after = after.sub(/\A\s*(?:of|for)\s+/i, '')
      before = source[0...match.begin(0)].to_s.sub(/\A.*?(?:найди|поищи|погугли|ищи|find|search|google)\s+/i, '')
      photo_subject_tokens(after).empty? ? before : after
    end

    def photo_subject_tokens(value)
      prose = value.to_s.gsub(/\b(?:в\s+интернете|в\s+сети|в\s+гугле|через\s+гугл|on\s+the\s+web|on\s+google)\b/i, ' ')
      search_words(prose) - %w[
        просто пожалуйста его ее их этот этого этой это вот мне нам найди поищи погугли покажи
        фото фотографию фотографии картинку изображение и the an of and please just some picture pictures
        photo photos image images find search show me for
      ]
    end

    def search_words(value)
      value.to_s.unicode_normalize(:nfc).downcase.tr('ё', 'е').scan(/[[:alnum:]]{2,}/)
    end

    def photo_query_matches_subject?(subject, query)
      words = photo_subject_tokens(query)
      subject.all? { |token| words.any? { |word| entity_token_match?(token, word) } }
    end

    # Classify only the current directive, never neighboring chatter. Explicit
    # compound requests retain generation; quoted examples and negations do
    # not count as instructions to draw.
    def existing_photo_lookup?
      return false unless photo_lookup_requested?
      return false if compound_photo_search_edit? || ImageGen::EditIntent.use_reference?(@text)
      prose = routing_text.gsub(/```.*?```|`[^`]*`|«[^»]*»|"[^"]*"/m, ' ')
      prose = prose.gsub(/(?:не|без|don't|do not)\s+(?:на|до|от|пере|под|за|с)?рису(?:й|йте)|(?:не|без)\s+генериру\S*/i, ' ')
      prose = prose.gsub(/(?:don't|do not|never)\s+(?:generate|create|draw)\b/i, ' ')
      prose = prose.gsub(/(?:не|без|don't|do not)\s+(?:измени|переделай|отредактируй|замени|убери|добавь|сними|переодень|поменяй|edit|add|change)\S*/i, ' ')
      !draw_requested? && !ImageGen::EditIntent.requested?(@text) && !prose.match?(/(?:создай|сгенерируй|нарисовать|generate|draw|create).{0,60}(?:картинк|изображени|фото|image|picture)/i)
    end
  end
end
