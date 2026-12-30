require_relative '_suno_source'

CONVERT_TO_WAV_SOURCE_TASK_TYPES = SunoSource::TYPES

Agent::ToolRegistry.register(
  name: 'convert_to_wav', effect: :paid, uses_audio: true,
  description: 'Экспорт песни бота из этого чата в WAV (44,1 кГц, 16 бит, стерео) для микса или без сжатия. Приоритет у дубля из ответа, иначе первый дубль последней готовой песни.',
  parameters: {
    'suno_task_id' => { type: 'string', description: 'Suno taskId конкретной песни, иначе пустая строка.' },
    'clip_index'   => { type: 'integer', optional: true, description: '1 или 2 при явном выборе дубля, иначе пропусти.' },
  },
  handler: ->(args, ctx) {
    role = ctx[:user]&.role
    if !ctx[:media_queue] && RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
      mins = RateLimiter.minutes_until_free(ctx[:chat_id], 'suno', role: role)
      next Agent::ToolResult.deferred(
        user_text:    RateLimiter.reply(ctx[:chat_id], 'suno', role: role),
        intent:       "конвертнуть в WAV через #{mins} мин",
        retry_in_min: mins
      )
    end

    if ctx[:harness]
      source, clip_index = SunoSource.clip(args, ctx)
      unless source
        next Agent::ToolResult.action(status: :failed, action: 'convert_to_wav',
          user_text: 'Не удалось определить дубль. Ответь на конкретную песню в этой теме.')
      end
      suno_task_id = source.external_id
    else
      suno_task_id = args['suno_task_id'].to_s.strip
      source = nil

      # Resolution chain: explicit arg → reply target → most recent.
      # Mirrors `cover_art` exactly so the same UX rules apply.
      if suno_task_id.empty? && ctx[:reply_to_message_id]
        bot_msg = Message.find_by(chat_id: ctx[:chat_id], role: 'bot',
                                  message_id: ctx[:reply_to_message_id])
        if bot_msg && bot_msg.bg_task_external_id
          source = BackgroundTask.where(chat_id: ctx[:chat_id],
                                        task_type: CONVERT_TO_WAV_SOURCE_TASK_TYPES,
                                        status: 'done')
                                 .where(external_id: bot_msg.bg_task_external_id).first
          suno_task_id = bot_msg.bg_task_external_id
        end
      end

      if suno_task_id.empty?
        source = BackgroundTask.where(chat_id: ctx[:chat_id],
                                      task_type: CONVERT_TO_WAV_SOURCE_TASK_TYPES,
                                      status: 'done')
                               .where.not(external_id: nil).order(id: :desc).first
        unless source
          next Agent::ToolResult.deferred(
            user_text:    'В этом чате я ещё не пела — не из чего делать WAV. Сначала попроси песню.',
            intent:       'сконвертировать в WAV, как только в чате появится песня',
            retry_in_min: nil
          )
        end
        suno_task_id = source.external_id
      end

      source ||= BackgroundTask.find_by(chat_id: ctx[:chat_id], external_id: suno_task_id)
      receipts = source&.params_hash&.dig('delivery_receipt')
      reply = receipts&.index { |item| item['message_id'] == ctx[:reply_to_message_id] } if ctx[:reply_to_message_id]
      replied_clip = reply ? reply + 1 : bot_msg&.body.to_s[%r{\(([12])/2\)\]\s*\z}, 1]
      clip_index = (args['clip_index'] || replied_clip || 1).to_i
      clip_index = 1 unless [1, 2].include?(clip_index)
    end
    if source&.params_hash&.dig('midi_mix')
      next 'Suno может вернуть только исходный кавер, без локального MIDI-сведения. WAV не заказан.'
    end

    source_title = source&.params_hash&.dig('title')
    source_performer = source&.params_hash&.dig('artist').to_s

    task = BackgroundTask.enqueue_agent_media!(ctx,
      task_type: 'suno_wav_convert',
      max_attempts: 60,
      params: {
        source_task_id:    suno_task_id,
        source_title:      source_title,
        source_performer:  source_performer,
        clip_index:        clip_index,
        audio_id:          source&.params_hash&.dig('delivery_result', clip_index - 1, 'audio_id'),
        forum_thread_id:   ctx[:forum_thread_id],
        user_uid:          ctx[:user]&.uid,
      }
    )
    Agent::ToolResult.action(
      status: :queued, action: 'convert_to_wav', task_id: task.id, task_type: task.task_type,
      phase: :queued, delivery: :pending,
      user_text: "Делаю WAV для «#{source_title || suno_task_id}» (клип #{clip_index}) — скоро придёт в чат"
    )
  }
)
