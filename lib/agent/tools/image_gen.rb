require_relative 'task_status'

module ImageGen
  HARNESS_DESCRIPTION = 'Создай изображение по просьбе пользователя. Передай готовый prompt со всеми требованиями. Для правки вложения или фото из ответа задай edit_source=true. Для конкретных исходников перечисли только нужные source_message_ids или reference_ids. В этом случае вложение автоматически не добавляется. Модель укажи только по просьбе пользователя.'.freeze
  HARNESS_PROMPT_DESCRIPTION = 'Полный текст, который получит генератор без доработки. Сохрани имена, надписи, язык, ограничения и все запрошенные правки. Включи нужные детали из диалога и visual_brief.'.freeze

  module EnqueueSnapshot
    module_function

    # Context and knowledge are serialized arrays. Keep complete rows and
    # prefer the replied-to message and recent rows inside a fixed budget.
    def capture(value, limit:, reply_to: nil, recent_first: true)
      rows = value.is_a?(String) ? JSON.parse(value) : value
      return '' unless rows.is_a?(Array)
      reply = rows.find { |row| row.is_a?(Hash) && (row['id'] || row[:id]).to_i == reply_to.to_i } if reply_to.to_i.positive?
      candidates = [reply, *(recent_first ? rows.reverse : rows)].compact.uniq
      selected = []
      candidates.each do |row|
        next unless row.is_a?(Hash) || row.is_a?(String)
        trial = selected + [row]
        selected = trial if JSON.generate(trial).bytesize <= limit
      end
      JSON.generate(rows.select { |row| selected.include?(row) }.uniq)
    rescue JSON::ParserError, TypeError
      ''
    end
  end

end

Agent::ToolRegistry.register(
  name: 'generate_image', effect: :paid, evidence_arguments: %w[prompt],
  description: 'Создай изображение по просьбе пользователя. Для поиска готовых картинок используй google_search. ' \
               'Иллюстрация к тексту создаётся с нуля. Исходники передавай только по запросу. Для правки, включая замену надписи, укажи edit_source=true и только заказанные изменения из запроса или принятого брифа. Подпись фото сама по себе не задаёт правку. ' \
               'Сохрани в prompt дословно имена из запроса и контекста, надписи, язык и ограничения. Если образ зависит от беседы или твоего выбора, заполни visual_brief. Неясный предмет уточни до заказа. ' \
               'Для новостей сначала прочти источники. В нейтральной сцене покажи 1–2 проверенных факта, каждый с отдельной подписью «По данным домен.издания, …». Для катастроф, конфликтов и расследований покажи последствия и открытые вопросы без реконструкции атаки и технических деталей. Полный анализ оставь в чате. ' \
               'Модель указывай только по прямой просьбе.',
  parameters: {
    'prompt'      => { type: 'string',  description: 'Исходный запрос без перевода и технических добавок. После поиска — готовое описание подтверждённых сцен на языке пользователя.' },
    'visual_brief' => { type: 'string', optional: true, description: 'Назови предмет и опиши его вид так, чтобы художник понял без переписки.' },
    'edit_source' => { type: 'boolean', description: 'true для правки фото из вложения, сообщения-источника ответа или указанного исходника.', optional: true },
    'reference_ids' => {
      type: 'array', optional: true, items: { type: 'string' },
      description: 'Только нужные ID из поиска этого хода, например ref-1.',
    },
    'source_message_ids' => {
      type: 'array', optional: true,
      items: { type: 'integer' },
      description: 'ID сообщений с photo=true в этой теме. Ищи через load_messages(photos_only=true), выбирай по содержимому через view_image. До 6 разных фото, у Qwen до 3. Превышение лимита явно выбранной модели остановит заказ.',
    },
    # enum/описание моделей строятся лениво из ImageGen::Catalog в
    # ToolRegistry.definitions_for (Settings ещё не загружен на этапе require'а тулов).
    'model'       => {
      type: 'string', optional: true,
      description: 'Без указания модели бот сам подберёт подходящую.',
      enum_source:        -> { ImageGen::Catalog.enum },
      desc_suffix_source: -> { "\n#{ImageGen::Catalog.describe_options}" },
    },
  },
  handler: ->(args, ctx) {
    harness = ctx[:harness]
    request = !harness && ctx[:user_initiated] && ctx[:request_text].present? ? ctx[:request_text].to_s : args['prompt'].to_s
    if harness && request.blank?
      next Agent::ToolResult.action(status: :failed, action: 'generate_image', user_text: 'Передай полный prompt для генератора.')
    end

    found_images = Array(ctx[:reference_images])
    if args['reference_ids'].present? && !ctx[:image_reference_key]
      next Agent::ToolResult.text('Укажи референсы из результатов поиска этого запроса.')
    end
    if (key = ctx[:image_reference_key])
      existing = BackgroundTask.find_by(chat_id: ctx[:chat_id], image_reference_key: key)
      if existing
        next Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(existing)])
      end
    end

    photo_present = ctx[:photo_source_present] || ctx[:image].is_a?(Hash)
    raw_sources = Array(args['source_message_ids'])
    if harness
      if raw_sources.any? { |id| !id.is_a?(Integer) || !id.between?(1, 2**63 - 1) }
        next Agent::ToolResult.action(status: :failed, action: 'generate_image', user_text: 'Укажи корректные номера сообщений с фото.')
      end
      explicit_sources = raw_sources.any? || found_images.any?
      if explicit_sources && args['edit_source'] == false
        next Agent::ToolResult.action(status: :failed, action: 'generate_image', user_text: 'Исходники несовместимы с edit_source=false.')
      end
      edit_requested = args['edit_source'] == true && !explicit_sources
    else
      edit_requested = ImageGen::EditIntent.edit_requested?(args, request: request, photo_present: photo_present)
    end
    inline = (edit_requested && ctx[:image].is_a?(Hash) && !ctx[:image][:data].to_s.empty?) ? [ctx[:image]] : []
    inline_id = ctx[:photo_source_message_id].to_i
    if raw_sources.size + inline.size + found_images.size > ImageGen::Catalog::MAX_SOURCE_CANDIDATES
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Слишком много исходных сообщений. Выбери не более 24 и попробуй снова.')
    end
    source_ids = raw_sources.map(&:to_i).select(&:positive?).uniq
    source_ids.delete(inline_id) if inline.any? && inline_id.positive?
    source_ids.unshift(inline_id) if edit_requested && inline.empty? && photo_present && inline_id.positive? && !source_ids.include?(inline_id)
    if source_ids.size + inline.size + found_images.size > ImageGen::Catalog::MAX_SOURCE_CANDIDATES
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Слишком много исходных сообщений. Выбери не более 24 и попробуй снова.')
    end
    if !harness && ctx[:user_initiated] && inline.empty? && found_images.empty? && source_ids.empty? && ImageGen::EditIntent.find_photo_then_edit?(request)
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Сначала нужно найти фото. Ответь на выбранное фото, и я смогу его отредактировать.')
    end
    if !harness && edit_requested && inline.empty? && found_images.empty? && source_ids.empty? && !photo_present
      source_id = ImageGen::EditSource.implicit_message_id(ctx, request)
      source_ids << source_id if source_id
    end
    stale_deferred_edit = !harness && !ctx[:user_initiated] && request.match?(/\A\s*дорисовать через \d+ мин:/i)
    if (edit_requested || stale_deferred_edit) && inline.empty? && found_images.empty? && source_ids.empty?
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Ответь на фото, которое нужно отредактировать.')
    end
    if !harness && ImageGen::Catalog.ambiguous_banana_request?(request)
      choices = ImageGen::Catalog.keys.select { |key| key.start_with?('nano-banana-') }.join(' или ')
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: "Какую модель выбрать: #{choices}?")
    end

    role = ctx[:user]&.role
    if !ctx[:media_queue] && RateLimiter.exceeded?(ctx[:chat_id], 'image', role: role)
      mins = RateLimiter.minutes_until_free(ctx[:chat_id], 'image', role: role)
      if edit_requested || source_ids.any?
        next Agent::ToolResult.action(status: :failed, action: 'generate_image',
          user_text: "#{RateLimiter.reply(ctx[:chat_id], 'image', role: role)} Повтори запрос ответом на нужное фото через #{mins} мин.")
      end
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: "#{RateLimiter.reply(ctx[:chat_id], 'image', role: role)} Повтори запрос через #{mins} мин.")
    end


    # Resolve identities without downloading on the listen thread. Different
    # message IDs can refer to the very same Telegram file.
    known_files = []
    if inline.any? && inline_id.positive?
      scope = Message.where(chat_id: ctx[:chat_id], message_id: inline_id)
      scope = scope.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_chat] || ctx[:forum_thread_id]
      known_files << scope.pick(:attachment_photo_file_id)
    end
    if source_ids.any?
      scope = Message.where(chat_id: ctx[:chat_id], message_id: source_ids)
      scope = scope.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_chat] || ctx[:forum_thread_id]
      files = scope.pluck(:message_id, :attachment_photo_file_id).to_h
      if source_ids.any? { |id| files[id].to_s.empty? }
        next Agent::ToolResult.action(status: :failed, action: 'generate_image',
          user_text: 'Не нашёл нужное фото в этом чате или теме. Ответь на фото, которое нужно отредактировать.')
      end

      source_ids = source_ids.reject do |id|
        file_id = files.fetch(id)
        duplicate = known_files.include?(file_id)
        known_files << file_id
        duplicate
      end
    end
    edit_intended = edit_requested || source_ids.any? || found_images.any?
    if harness
      requested_model = args['model']
      excluded_models = []
      count = inline.size + source_ids.size + found_images.size
      model_key = requested_model || (edit_intended ? ImageGen::Catalog.capable_model_for(count) : ImageGen::Catalog.default_key)
      # Opt-in models require independent evidence of a named user request.
      if !ImageGen::Catalog.entry(model_key) || (!ImageGen::Catalog.available_without_request?(model_key) &&
         ImageGen::Catalog.requested_key(ctx[:request_text]) != model_key)
        next Agent::ToolResult.action(status: :failed, action: 'generate_image', user_text: 'Эта модель недоступна без прямой просьбы пользователя.')
      end
      if count > ImageGen::Catalog.image_capacity(model_key)
        next Agent::ToolResult.action(status: :failed, action: 'generate_image', user_text: 'Выбранная модель не поддерживает столько исходников.')
      end
    else
      requested_model = ImageGen::Catalog.requested_key(request)
      excluded_models = ImageGen::Catalog.excluded_keys(request)
      model_key = requested_model || ImageGen::Catalog.allowed_key(args['model'], excluded_models)
    end
    unless model_key
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Нет доступной модели с учётом указанных исключений.')
    end
    if edit_intended && !ImageGen::Catalog.edit_supported?(model_key)
      if requested_model
        next Agent::ToolResult.action(status: :failed, action: 'generate_image',
          user_text: "#{model_key} не поддерживает редактирование. Выбери другую модель.")
      end
      model_key = ImageGen::Catalog.capable_model_for(1, excluded: excluded_models)
      unless model_key
        next Agent::ToolResult.action(status: :failed, action: 'generate_image',
          user_text: 'Нет доступной модели для редактирования картинки.')
      end
    end
    params = { request: request, user_uid: ctx[:user]&.uid, origin_user_id: ctx[:user]&.uid, model: model_key,
               user_requested_model: requested_model, model_explicit: !requested_model.nil?, excluded_models: excluded_models, edit_intended: edit_intended,
               missing_inline_source: !!(edit_requested && photo_present && inline.empty? && !inline_id.positive?) }
    if harness
      # Checkpoint the exact render payload before admission, including delayed jobs.
      params.merge!(prompt: request, harness: true, model_explicit: true)
    else
      params[:prompt_context] = ImageGen::EnqueueSnapshot.capture(ctx[:image_prompt_context], limit: 8000, reply_to: ctx[:reply_to_message_id])
      params[:prompt_knowledge] = ImageGen::EnqueueSnapshot.capture(ctx[:image_prompt_knowledge], limit: 4000, recent_first: false)
    end
    reply_id = ctx[:reply_to_message_id]
    if !harness && edit_intended && (source_ids.include?(reply_id) || (inline.any? && inline_id == reply_id))
      prior_brief = ImageGen::EditSource.prior_request(ctx)
      params[:prior_image_brief] = prior_brief if prior_brief
    end
    visual_brief = args['visual_brief'].to_s.strip
    params[:visual_brief] = visual_brief unless visual_brief.empty?
    if ctx[:verified_sources]
      params[:verified_sources] = ctx[:verified_sources]
      params[:verified_fact_refs] = ctx[:verified_fact_refs] if ctx[:verified_fact_refs]
      params[:verified_brief] = args.fetch('prompt')
    end
    params[:prompt_reply_to_message_id] = ctx[:reply_to_message_id] if ctx[:reply_to_message_id].to_i.positive?
    params[:forum_chat] = true if ctx[:forum_chat]
    params[:forum_thread_id] = ctx[:forum_thread_id] if ctx[:forum_thread_id]
    params[:reference_images] = found_images if found_images.any?
    params[:reference_message_ids] = ctx[:reference_message_ids] if ctx[:reference_message_ids].present?
    params[:required_reference_count] = ctx[:required_reference_count] if ctx[:required_reference_count]
    params[:input_images] = inline.map { |i| { data: i[:data], media_type: i[:media_type], source_message_id: inline_id.positive? ? inline_id : nil }.compact } if inline.any?
    params[:source_message_ids] = source_ids if source_ids.any?

    task = BackgroundTask.enqueue_agent_media!(ctx, task_type: 'image_generate', max_attempts: 60,
                                               params: params, image_reference_key: key)
    if key && !task.previously_new_record?
      next Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(task)])
    end
    user_text = edit_intended ? 'Редактирование картинки поставлено в очередь' \
                                : 'Картинка поставлена в очередь генерации'
    Agent::ToolResult.action(status: :queued, action: 'generate_image',
                             task_id: task.id, task_type: 'image_generate', user_text: user_text)
  }
)
