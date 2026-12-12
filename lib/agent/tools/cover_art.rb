SONG_TASK_TYPES = %w[suno_generate suno_add_vocals suno_cover_audio].freeze

module CoverArtSource
  module_function

  def resolve(args, ctx)
    songs = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: SONG_TASK_TYPES, status: 'done')
                          .where.not(external_id: [nil, ''])
    messages = Message.where(chat_id: ctx[:chat_id], role: 'bot')
    topic = ctx[:forum_thread_id]
    if ctx[:forum_chat] || !topic.nil?
      songs = songs.where("json_valid(params) AND json_extract(params, '$.forum_thread_id') IS ?", topic)
      messages = messages.where(message_thread_id: topic)
    end
    id = args['suno_task_id'].to_s.strip.presence
    id ||= messages.find_by(message_id: ctx[:reply_to_message_id])&.bg_task_external_id if ctx[:reply_to_message_id]
    source = id.present? ? songs.find_by(external_id: id) : songs.order(id: :desc).first
    return args.merge('suno_task_id' => source.external_id, 'source_title' => source.params_hash['title']) if source

    Agent::ToolResult.action(status: :failed, action: 'cover_art',
      user_text: 'Не нашла готовую песню в этой теме. Ответь на песню, для которой нужна обложка.')
  end
end

Agent::ToolRegistry.register(
  name: 'cover_art', effect: :paid, resolve_target: CoverArtSource.method(:resolve),
  description: 'Сгенерировать обложку (2 PNG-картинки) для песни, которую бот уже сгенерировал в этом чате. Используй когда пользователь просит обложку для прошлой/последней песни. Если пользователь ОТВЕЧАЕТ (replies) на конкретное аудио-сообщение бота — берётся именно та песня (через bg_task_external_id из messages.). Иначе — последняя успешная песня в текущей теме (любого типа: compose_song / add_vocals / cover_audio). Если хочешь конкретную — передай suno_task_id явно.',
  parameters: {
    'suno_task_id' => { type: 'string', optional: true, description: 'Опциональный Suno taskId (external_id из background_tasks) конкретной песни. Если пусто — будет резолв через reply_to (если есть) или последняя готовая песня в чате.' },
  },
  handler: ->(args, ctx) {
    role = ctx[:user]&.role
    if RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
      mins = RateLimiter.minutes_until_free(ctx[:chat_id], 'suno', role: role)
      next Agent::ToolResult.deferred(
        user_text:    RateLimiter.reply(ctx[:chat_id], 'suno', role: role),
        intent:       "сделать обложку через #{mins} мин",
        retry_in_min: mins
      )
    end

    target = CoverArtSource.resolve(args, ctx)
    next target if target.is_a?(Agent::ToolResult)

    suno_task_id = target.fetch('suno_task_id')
    source_title = target['source_title']
    task = BackgroundTask.enqueue_agent_media!(ctx,
      task_type: 'suno_cover_art',
      max_attempts: 60,
      params: {
        source_task_id: suno_task_id,
        source_title:   source_title,
        forum_thread_id: ctx[:forum_thread_id],
        user_uid:       ctx[:user]&.uid,
      }
    )
    Agent::ToolResult.action(
      status: :queued, action: 'cover_art', task_id: task.id, task_type: task.task_type,
      phase: :queued, delivery: :pending,
      user_text: "Рисую обложку для «#{source_title || suno_task_id}» — скоро будет в чате"
    )
  }
)
