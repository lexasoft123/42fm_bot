require_relative 'task_status'

module ImageGen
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
  description: 'Создаёт картинку через AI image generator. Два режима:
1) Text-to-image (по умолчанию) — генерация с нуля по тексту. Иллюстрация к обсуждаемому тексту или анализу — новое изображение. Не передавай edit_source и source_message_ids, если пользователь не просил изменить или использовать существующую картинку.
2) Image editing — если пользователь просит изменить картинку, включая замену надписи или заголовка, укажи edit_source=true. Используй прикреплённый или указанный исходник. Опиши только изменения из текущего запроса или явно принятого брифа. Подпись исходника сама по себе не задаёт правку. Для однозначной правки надписи без ссылки инструмент может сам найти недавнюю картинку в этой теме. Можно дополнительно использовать reference_ids из текущего поиска или картинки из истории чата через source_message_ids (например, объединить с фото, присланным раньше другим участником).

Если изображение зависит от поиска, сначала прочитай источники. Передай готовый самостоятельный визуальный бриф на языке пользователя: конкретные подтверждённые факты, сцены и запрошенный формат. Генератор не ищет новости. Для поясняющей иллюстрации по новостям выбери один-два ключевых подтверждённых факта и вырази остальное символически. Каждый выбранный факт вынеси на отдельную строку в буквальной подписи вида «По данным домен.издания, …», даже если прочитано несколько публикаций. Сцена должна оставаться нейтральной и не добавлять исторических подробностей. Список источников сам по себе не заменяет атрибуцию в подписи. Отдельно оставь в чате полный анализ. При освещении реальных катастроф, конфликтов или расследований используй редакционную схему последствий и открытых вопросов без реконструкции атаки или технических подробностей. Сохрани язык пользователя, надписи и ограничения. Если предмет изображения определяется в разговоре (включая тебя самого) или пользователь поручил тебе придумать образ, заполни visual_brief: назови предмет так, чтобы его понял художник без доступа к чату, и опиши выбранный видимый образ. Используй известную тебе идентичность собеседников. Если предмет неоднозначен, уточни его перед заказом. Для уже самостоятельного точного задания достаточно prompt.

КРИТИЧНО про имена: если пользователь назвал конкретных людей по имени/фамилии (артистов, политиков, участников чата, друзей, исторических персонажей, персонажей из фильмов/аниме) — ВСЕГДА сохраняй имена в prompt дословно. НЕ заменяй "Филипп Киркоров" на "артист с длинными кудрявыми волосами", "Путин" на "лысый мужчина в костюме", "Наруто" на "парень с повязкой". Если пользователь описал сцену с конкретными людьми раньше в контексте — подтяни имена из истории и явно укажи их в prompt. Бэкенд обрабатывает известные имена (артистов, политиков, персонажей) корректно; подмена описанием только ухудшает результат и раздражает пользователя. Если пользователь уже просил оставить имена — НЕ повторяй ту же ошибку.

НЕ используй для поиска существующих изображений — для этого google_search.',
  parameters: {
    'prompt'      => { type: 'string',  description: 'Для рисунка по результатам поиска — готовое описание сцен с подтверждёнными событиями на языке пользователя. Иначе — исходная формулировка пользователя без перевода и технических дополнений.' },
    'visual_brief' => { type: 'string', optional: true, description: 'Самостоятельное описание предмета и выбранного визуального решения, когда для них нужен контекст разговора или творческий выбор агента.' },
    'edit_source' => { type: 'boolean', description: 'true если редактируем фото из сообщения пользователя (или из того, на которое он ответил); false/опущен — генерация с нуля', optional: true },
    'reference_ids' => {
      type: 'array', optional: true, items: { type: 'string' },
      description: 'ID референсов из результатов поиска в текущем ходе, например ref-1. Передай только те, которые нужны для этой картинки.',
    },
    'source_message_ids' => {
      type: 'array', optional: true,
      items: { type: 'integer' },
      description: 'Точные id выбранных сообщений с photo: true из текущей темы. Для поиска старых фото используй load_messages с photos_only=true, а для выбора по содержимому — view_image перед генерацией. Можно использовать несколько фото как референсы для нового рисунка. Картинка текущего сообщения подключается через edit_source. После удаления дублей доступны максимум 6 картинок, Qwen — 3. Явно выбранная модель при превышении своего лимита остановит задачу; автоматически выбранная заменится подходящей.',
    },
    # enum/описание моделей строятся лениво из ImageGen::Catalog в
    # ToolRegistry.definitions_for (Settings ещё не загружен на этапе require'а тулов).
    'model'       => {
      type: 'string', optional: true,
      description: 'Какую модель использовать для генерации. Если пользователь не назвал конкретную модель — НЕ указывай, будет выбрана модель по умолчанию. Доступные модели:',
      enum_source:        -> { ImageGen::Catalog.enum },
      desc_suffix_source: -> { "\n#{ImageGen::Catalog.describe_options}" },
    },
  },
  handler: ->(args, ctx) {
    request = ctx[:user_initiated] && !ctx[:request_text].to_s.empty? ? ctx[:request_text].to_s : args['prompt'].to_s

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
    edit_requested = ImageGen::EditIntent.edit_requested?(args, request: request, photo_present: photo_present)
    inline = (edit_requested && ctx[:image].is_a?(Hash) && !ctx[:image][:data].to_s.empty?) ? [ctx[:image]] : []
    inline_id = ctx[:photo_source_message_id].to_i
    raw_sources = Array(args['source_message_ids'])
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
    if ctx[:user_initiated] && inline.empty? && found_images.empty? && source_ids.empty? && ImageGen::EditIntent.find_photo_then_edit?(request)
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Сначала нужно найти фото. Ответь на выбранное фото, и я смогу его отредактировать.')
    end
    if edit_requested && inline.empty? && found_images.empty? && source_ids.empty? && !photo_present
      source_id = ImageGen::EditSource.implicit_message_id(ctx, request)
      source_ids << source_id if source_id
    end
    stale_deferred_edit = !ctx[:user_initiated] && request.match?(/\A\s*дорисовать через \d+ мин:/i)
    if (edit_requested || stale_deferred_edit) && inline.empty? && found_images.empty? && source_ids.empty?
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Ответь на фото, которое нужно отредактировать.')
    end
    if ImageGen::Catalog.ambiguous_banana_request?(request)
      choices = ImageGen::Catalog.keys.select { |key| key.start_with?('nano-banana-') }.join(' или ')
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: "Какую модель выбрать: #{choices}?")
    end

    role = ctx[:user]&.role
    if RateLimiter.exceeded?(ctx[:chat_id], 'image', role: role)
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
    requested_model = ImageGen::Catalog.requested_key(request)
    excluded_models = ImageGen::Catalog.excluded_keys(request)
    model_key = requested_model || ImageGen::Catalog.allowed_key(args['model'], excluded_models)
    unless model_key
      next Agent::ToolResult.action(status: :failed, action: 'generate_image',
        user_text: 'Нет доступной модели с учётом указанных исключений.')
    end
    edit_intended = edit_requested || source_ids.any?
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
               missing_inline_source: !!(edit_requested && photo_present && inline.empty? && !inline_id.positive?),
               prompt_context: ImageGen::EnqueueSnapshot.capture(ctx[:image_prompt_context], limit: 8000, reply_to: ctx[:reply_to_message_id]),
               prompt_knowledge: ImageGen::EnqueueSnapshot.capture(ctx[:image_prompt_knowledge], limit: 4000, recent_first: false) }
    reply_id = ctx[:reply_to_message_id]
    if edit_intended && (source_ids.include?(reply_id) || (inline.any? && inline_id == reply_id))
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

    task = BackgroundTask.enqueue_agent_media!(ctx,
      task_type: 'image_generate',
      max_attempts: 60,
      params: params,
      image_reference_key: key
    )
    if key && !task.previously_new_record?
      next Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(task)])
    end
    user_text = edit_intended ? 'Редактирование картинки поставлено в очередь' \
                                : 'Картинка поставлена в очередь генерации'
    Agent::ToolResult.action(status: :queued, action: 'generate_image',
                             task_id: task.id, task_type: 'image_generate', user_text: user_text)
  }
)
