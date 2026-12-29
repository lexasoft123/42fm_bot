module RateLimiter
  # All Suno-family task types share the 'suno' bucket so the cap applies
  # whether the agent calls compose_song, add_vocals, cover_audio, cover_art,
  # or separate_vocals.
  TASK_TYPES = {
    'image' => %w[image_generate],
    'video' => %w[video_generate],
    'suno'  => %w[suno_generate suno_add_vocals suno_cover_audio suno_cover_art suno_separate_vocals suno_wav_convert]
  }.freeze

  RATE_LIMIT_REPLIES = {
    'video' => ['Следующее видео можно запустить через %{mins} мин.'],
    'image' => [
      "Не части, %{mins} мин жди ещё.",
      "Харэ спамить, следующая картинка через %{mins} мин.",
      "Охади, художник хуев. Через %{mins} мин.",
      "Лимит исчерпан. Следующая картинка через %{mins} мин, жди.",
    ],
    'suno' => [
      "Не гони, следующая песня через %{mins} мин.",
      "Харэ спамить, через %{mins} мин. сочиню ещё.",
      "Лимит исчерпан. Подожди %{mins} мин., меломан хуев.",
      "Всё, харэ. Следующая песня через %{mins} мин.",
    ]
  }.freeze

  # Resolve the rate-limit bucket for a (chat, service, role) triple.
  #   - Non-admin: per-chat chat.rate_limits[service] → global default → hardcoded.
  #   - Admin: the MORE PERMISSIVE of the per-chat bucket and the admin override
  #     (auth.rate_limits.admin[service]). So a super-admin RAISING their own cap
  #     via the /admin menu applies, but a restrictive per-chat/config-seeded
  #     value can't drop an admin below the admin override. Falls through to the
  #     global default / hardcoded when neither is set.
  # NOTE: menu edits and config seeds both live in chat.rate_limits (written by
  # Chat.sync_from_config!), so they're indistinguishable here — hence "more
  # permissive" rather than "the per-chat value always wins".
  # Counters stay per-chat-shared (the chat counter increments for everyone).
  def self.limit_for(chat_id, service, role: nil)
    chat     = Chat.find_by(chat_id: chat_id)
    per_chat = parse_rate_limits(chat&.rate_limits)&.dig(service)

    if role.to_s == 'admin'
      admin_limit = Settings.auth.dig('rate_limits', 'admin', service)
      return more_permissive(per_chat, admin_limit) if admin_limit
    end
    per_chat || Settings.auth.dig('rate_limits', service) || { 'max' => 1, 'window_minutes' => 20 }
  end

  # The bucket allowing higher throughput (max per minute) wins; nil loses.
  def self.more_permissive(a, b)
    return b unless a
    return a unless b
    rate = ->(l) { l['max'].to_f / [l['window_minutes'].to_f, 0.01].max }
    rate.call(a) >= rate.call(b) ? a : b
  end

  def self.parse_rate_limits(json)
    return nil if json.nil? || json.to_s.empty?
    JSON.parse(json)
  rescue JSON::ParserError
    nil
  end

  # Waiting media has not consumed quota. Its window starts on admission.
  STARTED_AT = 'COALESCE(rate_limit_at, created_at)'.freeze

  def self.recent(chat_id, service, limit)
    BackgroundTask.where(task_type: TASK_TYPES.fetch(service), chat_id: chat_id, run_at: nil)
                  .where("#{STARTED_AT} > ?", Time.now - limit.fetch('window_minutes') * 60)
  end

  def self.exceeded?(chat_id, service, role: nil)
    limit = limit_for(chat_id, service, role: role)
    recent(chat_id, service, limit).count >= limit.fetch('max')
  end

  def self.minutes_until_free(chat_id, service, role: nil)
    limit = limit_for(chat_id, service, role: role)
    # When a cap is lowered, more than one existing slot may have to expire.
    slot = recent(chat_id, service, limit).order(Arel.sql("#{STARTED_AT} DESC"))
      .offset([limit.fetch('max') - 1, 0].max).select(:rate_limit_at, :created_at).first
    return 0 unless slot

    expiry = (slot.rate_limit_at || slot.created_at) + limit.fetch('window_minutes') * 60
    [((expiry - Time.now) / 60).ceil, 1].max
  end

  def self.reply(chat_id, service, role: nil)
    mins     = minutes_until_free(chat_id, service, role: role)
    template = RATE_LIMIT_REPLIES[service].sample
    template % { mins: mins }
  end
end
