require_relative 'hindsight_memory'

module ChatContext
  PROOF_FOLLOWUP = /\A\s*(?:пруфани|поищи источники|дай (?:пруфы|источники|ссылки)|подтверди это|погугли|загугли|иди гугли|prove it|find sources|check the sources)[.!?\s]*\z/i
  EXPLICIT_SOURCE_REQUEST = /\A\s*(?:(?:пожалуйста|please),?\s+)?(?:перескажи|суммируй|кратко\s+объясни|объясни|summarize|explain)(?:\s+(?:следующее|этот текст|этот документ|this(?:\s+text)?))?\s*[:\n]\s*\S/i
  SELECT_COLS = 'messages.id, messages.message_id, messages.reply_to_message_id, ' \
                'messages.message_thread_id, messages.forwarded, messages.edited_at, ' \
                'messages.role, messages.body, messages.attachment_file_id, ' \
                'messages.attachment_mime_type, messages.attachment_title, ' \
                'messages.attachment_performer, messages.attachment_duration, ' \
                'messages.attachment_photo_file_id, messages.attachment_video_file_id, ' \
                'users.uid, users.name, users.first_name, users.last_name'.freeze

  def get_chat_context(chat_id, thread_id: nil, forum_chat: false, through_message_id: nil, include_reactions: false)
    scope = Message.left_outer_joins(:user).select(ChatContext::SELECT_COLS).where(chat_id: chat_id)
    # Callers pass thread_id only after confirming that the live Telegram chat
    # is a forum. A nil value preserves the full-chat behavior needed by normal
    # groups, where Telegram may use message_thread_id for reply roots rather
    # than forum topics. The General topic can also use nil.
    scope = scope.where(message_thread_id: thread_id) if forum_chat || !thread_id.nil?
    if through_message_id.to_i.positive?
      # Intake runs ahead of queued replies. Include prior answers even if
      # Telegram assigned their final message ID after this request arrived.
      scope = scope.where(<<~SQL, origin: through_message_id)
        messages.message_id IS NULL OR messages.message_id <= :origin
        OR (messages.role = 'bot' AND messages.reply_to_message_id < :origin)
      SQL
    end

    rows = scope
      .order('messages.created_at DESC')
      .limit(Settings.chat_gpt['context_messages_size'])
      .reverse
      .to_a

    present = rows.map(&:message_id).compact.to_set
    missing = rows.map(&:reply_to_message_id).compact.reject { |id| present.include?(id) }.uniq

    backfill = missing.empty? ? [] : scope.where(message_id: missing).to_a

    messages = backfill + rows
    reactions = include_reactions ? MessageReaction.for_context(chat_id, messages) : {}
    messages.map do |row|
      serialized = ChatContext.serialize_msg(row)
      serialized[:reactions] = reactions[row.id].map(&:context_entry) if reactions.key?(row.id)
      serialized
    end.to_json
  rescue => e
    LOGGER.warn "[chat=#{chat_id}] #{self.class.name}#get_chat_context: #{e.message}"
    ''
  end

  def get_relevant_knowledge(query, chat_id, hindsight_query: nil)
    return '' unless Settings._settings.respond_to?(:knowledge) && Settings.knowledge
    return '' unless HindsightMemory.fact_search?(chat_id) || Settings.chat_gpt.dig('settings', 'embedder')
    top_k = Settings.knowledge['top_k']
    options = { chat_id: chat_id, top_k: top_k }
    options[:hindsight_query] = hindsight_query if hindsight_query
    facts = KnowledgeBase.search(query, **options)
    return '' if facts.empty?
    facts.map { |k| { topic: k.topic, fact: k.content } }.to_json
  rescue => e
    LOGGER.warn "[chat=#{chat_id}] #{self.class.name}#get_relevant_knowledge: #{e.message}"
    ''
  end

  # Structured identity object for a user row. Only includes fields that
  # carry a non-blank value, so the agent never has to defend against
  # empty strings or orphan parens. `uid` lets the agent mention users
  # without a Telegram username via `[Name](tg://user?id=UID)`.
  def self.identity_for_row(r)
    o = {}
    o[:uid]        = r.uid.to_i              if r.try(:uid).to_i.positive?
    o[:username]   = r.name.to_s.strip       if r.try(:name)       && !r.name.to_s.strip.empty?
    o[:first_name] = r.first_name.to_s.strip if r.try(:first_name) && !r.first_name.to_s.strip.empty?
    o[:last_name]  = r.last_name.to_s.strip  if r.try(:last_name)  && !r.last_name.to_s.strip.empty?
    o.empty? ? { unknown: true } : o
  end

  # Flat human-readable label, used by the agent_prompt trigger line.
  # Same precedence as identity_for_row but collapsed to a string for
  # one-line contexts. Shared with Agent::Runner#trigger_user_display so
  # the trigger line and serialize_msg rows agree on every edge case.
  def self.display_name(name:, first_name:, last_name:)
    uname = name.to_s.strip
    full  = [first_name, last_name].compact.map { |s| s.to_s.strip }.reject(&:empty?).join(' ')
    return 'unknown' if uname.empty? && full.empty?
    return full     if uname.empty?
    return uname    if full.empty?
    "#{uname} (#{full})"
  end

  def self.serialize_msg(r)
    h = {}
    h[:id] = r.message_id if r.message_id
    h[:role] = (r.role == 'bot') ? 'bot' : 'user'
    h[:reply_to] = r.reply_to_message_id if r.reply_to_message_id
    h[:thread] = r.message_thread_id if r.message_thread_id
    h[:fwd] = true if r.forwarded
    h[:edited] = true if r.try(:edited_at)
    # Surface the audio attachment + its known metadata so the agent can
    # both locate an earlier upload (cover_audio without a Telegram-reply)
    # AND name the output cover after the actual track instead of
    # inferring from prior chat context. The flag is `audio: true` for
    # back-compat; the metadata sub-fields are nil-safe.
    if r.try(:attachment_file_id)
      h[:audio] = true
      meta = {}
      meta[:title]     = r.attachment_title     if r.try(:attachment_title)
      meta[:performer] = r.attachment_performer if r.try(:attachment_performer)
      meta[:duration]  = r.attachment_duration  if r.try(:attachment_duration)
      meta[:mime]      = r.attachment_mime_type if r.try(:attachment_mime_type)
      h[:audio_meta] = meta unless meta.empty?
    end
    # `photo: true` tells the agent an image is attached to this message and
    # can be fetched on demand via the view_image tool (by message `id`).
    # The file_id itself stays DB-internal — it's an opaque handle and would
    # only bloat the context.
    h[:photo] = true if r.try(:attachment_photo_file_id)
    h[:video] = true if r.try(:attachment_video_file_id)
    h[:who] = (r.role == 'bot') ? { name: 'Жзяцля' } : identity_for_row(r)
    h[:msg] = r.body
    h
  end
end
