require_relative '../../video_gen'
require_relative 'task_status'

module VideoGen
  module Tool
    NAME = 'generate_video'.freeze
    TASK_TYPE = 'video_generate'.freeze

    module_function

    def enqueue(args, ctx)
      origin = ctx[:message_id]
      return failure('Запроси видео отдельным сообщением.') unless ctx[:user_initiated] && ctx[:user] && valid_id?(origin)
      return failure('Генерация видео выключена.') unless VideoGen.enabled?

      output = ctx[:video_output]
      key = output ? [origin, *output].join(':') : origin.to_s
      requests = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: TASK_TYPE)
      request = requests.where(video_request_key: key)
      existing = request.first
      return receipt(existing) if existing

      prompt = args['prompt'].strip if args['prompt'].is_a?(String)
      unless prompt && prompt.length.between?(1, MAX_PROMPT_CHARS)
        return failure("Опиши ролик в пределах #{MAX_PROMPT_CHARS} символов.")
      end

      ids = args.fetch('source_message_ids', [])
      unless ids.is_a?(Array) && ids.size <= MAX_IMAGE_REFERENCES + MAX_VIDEO_REFERENCES &&
             ids.all? { |id| valid_id?(id) && id <= origin } && ids.uniq.size == ids.size
        return failure('Укажи уникальные ID исходных сообщений из этой темы.')
      end

      sources = selected_sources(ids, ctx)
      if sources.any? { |asset| asset.nil? || (!asset[:image_file_id].present? && !asset[:video_file_id].present?) }
        return failure('Не нашёл выбранный референс в этой теме. Пришли его заново или ответь на исходное сообщение.')
      end
      images = sources.filter_map { |asset| asset[:image_file_id].presence }
      videos = sources.filter_map { |asset| asset[:video_file_id].presence }
      if images.size > MAX_IMAGE_REFERENCES || videos.size > MAX_VIDEO_REFERENCES
        return failure("Для одного ролика доступно до #{MAX_IMAGE_REFERENCES} фото и #{MAX_VIDEO_REFERENCES} видеореференса.")
      end
      if images.uniq.size != images.size || videos.uniq.size != videos.size
        return failure('Одно и то же фото или видео можно указать один раз.')
      end
      if sources.any? { |asset| asset[:video_file_id].present? && asset[:video_file_size].to_i > MAX_VIDEO_BYTES }
        return failure("Видеореференс должен быть не больше #{MAX_VIDEO_BYTES / 1_000_000} МБ.")
      end

      model = args.fetch('model', DEFAULT_MODEL)
      return failure('Доступные модели: Wan 3.0 и Seedance 2.5 Flash.') unless MODELS.key?(model)

      mode = args['mode']
      unless VideoGen.valid_sources?(mode, images, videos)
        return failure('Для режима «первый кадр» выбери одно фото. Для режима «референс» выбери фото или видео.')
      end

      BackgroundTask.transaction do
        # A write acquires SQLite's writer lock even if the chat row is absent.
        # Execute it directly so loading Chat's schema can't take a read snapshot first.
        connection = BackgroundTask.connection
        connection.execute("UPDATE chats SET updated_at = updated_at WHERE chat_id = #{connection.quote(ctx[:chat_id])}")
        duplicate = request.first
        next receipt(duplicate) if duplicate

        conflicting = output ? requests.exists?(video_request_key: origin.to_s) :
          requests.where('video_request_key LIKE ?', "#{origin}:%").exists?
        if conflicting
          next failure('Для этого сообщения уже есть видеозадачи. Продолжи по исходным вариантам или явно запроси недостающий ролик отдельно.')
        end

        role = ctx[:user].role
        if !ctx[:media_queue] && RateLimiter.exceeded?(ctx[:chat_id], 'video', role: role)
          next failure(rate_limit_reply(ctx[:chat_id], role: role))
        end

        task = BackgroundTask.enqueue_agent_media!(ctx, task_type: TASK_TYPE, max_attempts: MAX_ATTEMPTS,
          video_request_key: key, params: { prompt: prompt, mode: mode, model: model, image_file_ids: images, video_file_ids: videos,
            user_uid: ctx[:user].uid, origin_user_id: ctx[:user].uid,
            forum_chat: ctx[:forum_chat], forum_thread_id: ctx[:forum_thread_id] }.compact)
        receipt(task)
      end
    end

    def selected_sources(ids, ctx)
      live = (ctx[:video_references] || {}).slice(*ids)
      missing_ids = ids - live.keys
      scope = Message.where(chat_id: ctx[:chat_id], message_id: missing_ids)
      scope = scope.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_chat] || ctx[:forum_thread_id]
      stored = scope.pluck(:message_id, :attachment_photo_file_id, :attachment_video_file_id, :attachment_video_file_size)
        .to_h { |id, photo, video, size| [id, { image_file_id: photo, video_file_id: video, video_file_size: size }] }
      assets = stored.merge(live)
      ids.map { |id| assets[id] }
    end

    def valid_id?(id)
      id.is_a?(Integer) && id.positive?
    end

    def failure(message)
      Agent::ToolResult.action(status: :failed, action: NAME, task_type: TASK_TYPE, user_text: message)
    end

    def rate_limit_reply(chat_id, role:)
      limit = RateLimiter.limit_for(chat_id, 'video', role: role)
      "Лимит видео — #{limit.fetch('max')} за #{limit.fetch('window_minutes')} мин. " \
        "#{RateLimiter.reply(chat_id, 'video', role: role)}"
    end

    def receipt(task)
      Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(task)])
    end
  end
end

Agent::ToolRegistry.register(
  name: VideoGen::Tool::NAME, effect: :paid, evidence_arguments: %w[prompt mode source_message_ids],
  description: 'Только по заказу нового ролика (5 с, 720p), без монтажа или продления. Для каждого выбранного варианта сделай отдельный вызов в одном пакете по порядку, статус бери из его результата. ' \
               'text — без исходников, image — одно фото как первый кадр, reference — новая сцена по 1–3 фото и/или одному клипу. Если исходник не найден, уточни. ' \
               'В prompt нумеруй по порядку ID каждого типа. Wan по умолчанию (Image 1, Video 1), Seedance только по прямой просьбе (@Image1, @Video1).',
  parameters: {
    'prompt' => { type: 'string', description: 'Сцена, действие, камера и звук по-английски. Реплики и надписи дословно, новые на запрошенном языке.' },
    'mode' => { type: 'string', enum: VideoGen::MODES.keys, description: 'Режим по типу исходников.' },
    'model' => { type: 'string', enum: VideoGen::MODELS.keys, optional: true,
                 description: 'Только по явному запросу модели.' },
    'source_message_ids' => { type: 'array', items: { type: 'integer' }, optional: true,
                              description: 'Для image и reference обязательны уникальные ID сообщений с фото или видео из текущей темы. Ищи старые клипы через load_messages(videos_only=true).' },
  },
  handler: VideoGen::Tool.method(:enqueue)
)
