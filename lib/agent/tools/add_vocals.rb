require_relative '_suno_language_rule'
require_relative '_suno_retry'
require_relative '../../pending_audio_request'

Agent::ToolRegistry.register(
  name: 'add_vocals', effect: :paid, uses_audio: true,
  description: 'Добавляет вокал поверх записи по явной просьбе. Для кавера используй cover_audio, для новой песни без записи — compose_song.',
  parameters: {
    'theme'         => { type: 'string', optional: true, description: 'Тема для композитора при отсутствии готовых слов. ' + SUNO_LANGUAGE_RULE_RU },
    'lyrics'        => { type: 'string', optional: true, description: 'Слова пользователя дословно, сохрани переносы, пунктуацию и секции.' },
    'language'      => { type: 'string', optional: true, description: 'Только явно заданный язык вокала.' },
    'style'         => { type: 'string', description: 'Вокал и стиль через запятую по-английски, без имён артистов.' },
    'title'         => { type: 'string', description: 'Название трека.' },
    'upload_url'    => { type: 'string', description: 'Прямая ссылка пользователя, для вложения — пустая строка.' },
    'vocal_gender' => SUNO_VOCAL_GENDER_PARAM,
    'negative_tags' => { type: 'string', description: SUNO_NEGATIVE_TAGS_DESC },
    'with_cover_art' => { type: 'boolean', description: 'true только по просьбе добавить обложку.' },
    'model'         => SUNO_MODEL_PARAM,
    'max_mode' => SUNO_MAX_MODE_PARAM,
    'retry_of_task_id' => { type: 'integer', optional: true, description: 'Только повтор сбоя. Номер из add_vocals_failed, исходник и пустые параметры восстановятся.' },
  },
  handler: ->(args, ctx) {
    retry_src, retry_key, retry_error, retry_root = SunoRetry.resolve(args, ctx, 'suno_add_vocals')
    next retry_error if retry_error

    rp = retry_src ? retry_src.params_hash : {}
    arg = ->(key) { v = args[key].to_s; v.strip.empty? ? rp[key].to_s : v }
    max_mode = args['max_mode'] == true
    model, model_error = SunoToolModel.resolve(args['model'], inherited: rp['model'], max_mode: max_mode)
    next model_error if model_error
    model ||= Settings.suno['model'] || SunoClient::DEFAULT_MODEL if ctx[:harness]

    upload_url = args['upload_url'].to_s.strip
    upload_file_id = nil
    if upload_url.empty? && retry_src
      upload_url     = rp['upload_url'].to_s
      upload_file_id = rp['upload_file_id']
    end
    if upload_url.empty? && !retry_src && ctx[:audio] && ctx[:audio][:file_id] &&
       (!ctx[:harness] || %i[message reply].include?(ctx[:audio_source] || ctx[:audio][:source]))
      upload_file_id = ctx[:audio][:file_id]
      upload_url = TelegramFile.public_url(ctx[:api], upload_file_id, chat_id: ctx[:chat_id]).to_s
      next 'Не получилось забрать этот файл из Telegram (бот может скачивать файлы только до 20 МБ). Пришли файл поменьше или прямую ссылку.' if upload_url.empty?
    end

    role = ctx[:user]&.role
    if upload_url.empty? && upload_file_id.blank?
      unless RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
        offer = PendingAudioRequest.offer(ctx, tool: 'add_vocals')
        next offer if offer
      end
      next Agent::ToolResult.deferred(
        user_text:    'Прикрепи аудиофайл или дай прямую ссылку на трек — иначе подпеть не к чему.',
        intent:       'подпеть к треку, как только пользователь его пришлёт',
        retry_in_min: nil
      )
    end

    if !ctx[:media_queue] && RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
      mins = RateLimiter.minutes_until_free(ctx[:chat_id], 'suno', role: role)
      next Agent::ToolResult.deferred(
        user_text:    RateLimiter.reply(ctx[:chat_id], 'suno', role: role),
        intent:       "подпеть через #{mins} мин: #{(args['title'] || 'трек').to_s.slice(0, 80)}#{retry_src ? " (add_vocals с retry_of_task_id=#{retry_src.id})" : ''}#{SunoToolModel.intent_suffix(model, max_mode: max_mode)}",
        retry_in_min: mins
      )
    end

    theme = arg.call('theme')
    language = arg.call('language').presence
    brief_changed = retry_src && (theme.strip != rp['theme'].to_s.strip ||
                                 language.to_s.strip != rp['language'].to_s.strip)
    lyrics = args['lyrics'].to_s.presence
    lyrics ||= rp['lyrics'].presence unless brief_changed
    request = ctx[:request_text].to_s.presence
    request = rp['request'].presence || request if retry_src && !brief_changed
    lyric_fields = if retry_src && !brief_changed && lyrics.nil? && !rp.key?('lyrics')
      {} # Let the handler recognize verbatim lyrics held in a legacy theme.
    else
      { lyrics: lyrics }
    end

    voice = ctx[:harness] ? args['vocal_gender'] || rp['vocal_gender'] : SunoVoice.resolve(args, ctx, inherited: rp['vocal_gender'])
    PendingAudioRequest.clear_for(ctx) # a task is being created — the follow-up is moot
    task = BackgroundTask.enqueue_agent_media!(ctx,
      task_type: 'suno_add_vocals',
      song_request_key: retry_key,
      max_attempts: 60,
      params: {
        harness:          ctx[:harness] == true,
        upload_url:       upload_url,
        upload_file_id:   upload_file_id, # fresh Telegram link at submit time
        theme:            theme,
        language:         language,
        request:          request,
        style:            arg.call('style'),
        title:            arg.call('title').strip.empty? ? 'Песня от 42FM' : arg.call('title'),
        vocal_gender:     voice,
        negative_tags:    arg.call('negative_tags'),
        with_cover_art:   args['with_cover_art'] == true,
        model:            model, # validated; a retry keeps the failed task's model unless overridden
        max_mode:         max_mode,
        retry_of_task_id: retry_src&.id,
        retry_root_id:    retry_root,
        forum_thread_id:  ctx[:forum_thread_id],
        user_uid:         ctx[:user]&.uid,
      }.merge(lyric_fields)
    )
    suffix = args['with_cover_art'] == true ? ' (после песни придёт обложка)' : ''
    Agent::ToolResult.action(
      status: :queued, action: 'add_vocals', task_id: task.id, task_type: task.task_type,
      phase: :queued, delivery: :pending,
      user_text: "Беру трек, подпою — скоро будет в чате#{suffix}"
    )
  }
)
