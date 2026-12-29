require_relative '_suno_language_rule'
require_relative '../../pending_audio_request'

Agent::ToolRegistry.register(
  name: 'cover_audio', effect: :paid, uses_audio: true,
  description: 'Кавер исходного аудио в новом стиле, два варианта. Из MP3 слова не извлекаются. Для замены голоса в песне бота используй compose_song с performance_only=true и vocal_timing=fixed_backing, для вокала поверх записи — add_vocals, для минуса оригинала — separate_vocals.',
  parameters: {
    'style'         => { type: 'string', description: 'Целевой стиль только здесь, через запятую по-английски, без имён артистов.' },
    'title'         => { type: 'string', description: 'Название трека.' },
    'lyrics'        => { type: 'string', description: 'Дословные слова пользователя или полный текст песни бота с запрошенными правками. При смене стиля в ответе на песню бота оставь пустым для повтора исходных слов. Без текста оставь пустым и заполни topic. ' + SUNO_LANGUAGE_RULE_RU },
    'topic'         => { type: 'string', description: 'Тема новых слов до 500 символов без стиля и инструментов. Для готовых слов оставь пустым. ' + SUNO_LANGUAGE_RULE_RU },
    'upload_url'    => { type: 'string', description: 'Прямая ссылка пользователя, для вложения — пустая строка.' },
    'vocal_gender' => SUNO_VOCAL_GENDER_PARAM,
    'negative_tags' => { type: 'string', description: SUNO_NEGATIVE_TAGS_DESC },
    'instrumental'  => { type: 'boolean', description: 'true для кавера без вокала или инструментального исходника без просьбы добавить вокал. Тогда lyrics и topic игнорируются.' },
    'with_cover_art' => { type: 'boolean', description: 'true только по просьбе добавить обложку.' },
    'model'         => SUNO_MODEL_PARAM,
    'max_mode' => SUNO_MAX_MODE_PARAM,
    'retry_of_task_id' => { type: 'integer', optional: true, description: 'Только повтор сбоя. Номер из cover_failed, исходник и пустые параметры восстановятся.' },
  },
  handler: ->(args, ctx) {
    revision = ctx[:cover_revision]
    if revision
      next revision.offer unless revision.requested?
      args = revision.arguments(args)
      unless args['style'].to_s.strip.length.between?(1, 1000)
        next 'Передай полное описание изменённого стиля в пределах 1000 знаков.'
      end
    end
    retry_src = nil
    if (retry_id = args['retry_of_task_id'].to_s[/\A\d+\z/])
      retry_src = BackgroundTask.where(id: retry_id.to_i, chat_id: ctx[:chat_id],
                                       task_type: 'suno_cover_audio', status: 'failed').first
      next "Неудавшегося кавера task ##{retry_id} в этом чате нет — повторять нечего. Попроси пользователя прислать трек заново." unless retry_src
      # A failed task stays 'failed' forever, so without this the same source
      # could be retried twice — e.g. the user says "повтори" after a
      # rate-limited retry already left a due intention for cron — and Suno
      # bills both. Same dedup shape as SunoTaskHandler#maybe_chain_cover_art.
      prior = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: 'suno_cover_audio', status: %w[pending done])
                            .where("json_extract(params, '$.retry_of_task_id') = ?", retry_src.id).order(id: :desc).first
      if prior
        next prior.status == 'done' ?
          "Повтор task ##{retry_src.id} уже сделан (task ##{prior.id}) — второй раз не запускаю." :
          "Повтор task ##{retry_src.id} уже в работе (task ##{prior.id}) — дождись результата, второй раз не запускаю."
      end
    end
    rp = retry_src ? retry_src.params_hash : {}
    previous = revision&.job&.params_hash || rp
    arg = ->(key) { v = args[key].to_s; v.strip.empty? ? rp[key].to_s : v }
    max_mode = args['max_mode'] == true
    model, model_error = SunoToolModel.resolve(args['model'], inherited: previous['model'], max_mode: max_mode)
    next model_error if model_error

    upload_url = args['upload_url'].to_s.strip
    upload_file_id = nil
    if revision || (upload_url.empty? && retry_src)
      upload_file_id = previous['upload_file_id']
      upload_url = previous['upload_url'].to_s unless revision && upload_file_id.present?
    end
    if !revision && upload_url.empty? && ctx[:audio] && ctx[:audio][:file_id]
      upload_file_id = ctx[:audio][:file_id]
      upload_url = TelegramFile.public_url(ctx[:api], upload_file_id, chat_id: ctx[:chat_id]).to_s
      next 'Не получилось забрать этот файл из Telegram (бот может скачивать файлы только до 20 МБ). Пришли файл поменьше или прямую ссылку.' if upload_url.empty?
    end

    role = ctx[:user]&.role
    if upload_url.empty? && upload_file_id.blank?
      unless RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
        offer = PendingAudioRequest.offer(ctx, tool: 'cover_audio')
        next offer if offer
      end
      next Agent::ToolResult.deferred(
        user_text:    'Прикрепи аудиофайл или дай прямую ссылку — иначе кавер делать не из чего.',
        intent:       'сделать кавер, как только пользователь пришлёт исходник',
        retry_in_min: nil
      )
    end

    if !ctx[:media_queue] && RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
      mins = RateLimiter.minutes_until_free(ctx[:chat_id], 'suno', role: role)
      next Agent::ToolResult.deferred(
        user_text:    RateLimiter.reply(ctx[:chat_id], 'suno', role: role),
        intent:       "сделать кавер через #{mins} мин: #{(args['title'] || 'трек').to_s.slice(0, 80)}#{retry_src ? " (cover_audio с retry_of_task_id=#{retry_src.id})" : ''}#{SunoToolModel.intent_suffix(model, max_mode: max_mode)}",
        retry_in_min: mins
      )
    end

    # Source-lyrics fallback: when user replied to a previously-generated
    # bot Suno song and didn't provide explicit `lyrics`, copy them from
    # the source task. Mirrors `cover_art`'s reply-target resolution. Lets
    # "ответь на песню → бот, сделай этот трек в стиле джаза" reuse the
    # original lyrics even when they've scrolled past the chat-context
    # window. Source priority: source.params['lyrics'] (compose_song's
    # locally-composed text) → first clip's :lyrics in source.result
    # (add_vocals/cover_audio paths, mapped from Suno's response).
    resolved_lyrics = arg.call('lyrics')
    if !revision && resolved_lyrics.strip.empty? && ctx[:reply_to_message_id]
      bot_msg = Message.find_by(chat_id: ctx[:chat_id], role: 'bot',
                                message_id: ctx[:reply_to_message_id])
      if bot_msg && bot_msg.bg_task_external_id
        source = BackgroundTask.where(chat_id: ctx[:chat_id],
                                      task_type: SONG_TASK_TYPES, status: 'done')
                               .where(external_id: bot_msg.bg_task_external_id).first
        if source
          clips = begin
            JSON.parse(source.result.to_s)
          rescue JSON::ParserError
            nil
          end
          src_lyrics = SunoClient.lyrics_for(source.params_hash, clips)
          resolved_lyrics = src_lyrics unless src_lyrics.empty?
        end
      end
    end

    instrumental = args['instrumental'] == true || rp['instrumental'] == true
    PendingAudioRequest.clear_for(ctx) # a task is being created — the follow-up is moot
    task = BackgroundTask.enqueue_agent_media!(ctx,
      task_type: 'suno_cover_audio',
      song_request_key: revision && "cover-revision:#{revision.confirmation_id || ctx.fetch(:message_id)}",
      max_attempts: 60,
      params: {
        revision_of_task_id: revision&.job&.id,
        cover_requirements: revision ? revision.requirements + [revision.feedback] : rp['cover_requirements'] || [ctx[:request_text]].compact,
        upload_url:       upload_url,
        # Lets the handler resolve a fresh Telegram link at submit time
        # (getFile links expire; a retry may run much later).
        upload_file_id:   upload_file_id,
        style:            arg.call('style'),
        title:            arg.call('title').strip.empty? ? 'Кавер от 42FM' : arg.call('title'),
        lyrics:           resolved_lyrics,
        topic:            arg.call('topic'),
        vocal_gender:     SunoVoice.resolve(args, ctx, request: revision&.feedback || ctx[:request_text], inherited: rp['vocal_gender'], instrumental: instrumental),
        negative_tags:    arg.call('negative_tags'),
        instrumental:     instrumental,
        with_cover_art:   args['with_cover_art'] == true,
        model:            model, # validated; a retry keeps the failed task's model unless overridden
        max_mode:         max_mode,
        retry_of_task_id: retry_src&.id,
        forum_thread_id:  ctx[:forum_thread_id] || rp['forum_thread_id'],
        user_uid:         ctx[:user]&.uid,
      }
    )
    suffix = args['with_cover_art'] == true ? ' (после трека придёт обложка)' : ''
    Agent::ToolResult.action(
      status: :queued, action: 'cover_audio', task_id: task.id, task_type: task.task_type,
      phase: :queued, delivery: :pending,
      user_text: "Делаю кавер — скоро будут 2 варианта в чате#{suffix}"
    )
  }
)
