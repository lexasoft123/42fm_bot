module AgentV2
  # Branches are reconstructed from Telegram links. Only the model judges
  # whether an unlinked follow-up continues an earlier conversation.
  module Threads
    module_function

    def definition(conversation)
      conversation.definition('load_threads', 'Последние ветки текущей темы. По умолчанию только автора запроса. Для разговора нескольких участников выбери topic. Это обзор. Для зависимого действия прочитай полные сообщения через load_messages.',
        { type: 'object', additionalProperties: false,
          properties: { 'scope' => { type: 'string', enum: %w[mine topic] } } })
    end

    def load(ctx, scope)
      rows = Message.left_outer_joins(:user).where(chat_id: ctx.fetch(:chat_id), forwarded: [nil, false])
      if ctx[:forum_chat] || ctx[:private_chat] || ctx[:forum_thread_id]
        rows = rows.where(message_thread_id: ctx[:forum_thread_id])
      end
      rows = rows.where('messages.message_id > 0 AND (messages.message_id < :origin OR
        (messages.role = :bot AND messages.reply_to_message_id < :origin))', origin: ctx.fetch(:message_id), bot: 'bot')
        .order(message_id: :desc).limit(50)
        .select('messages.message_id, messages.reply_to_message_id, messages.user_uid, messages.role,
                 substr(messages.body, 1, 241) AS body, users.name AS username')
      owner = ctx.fetch(:user).uid
      branches = {}
      by_id = {}
      rows.to_a.reverse_each do |row|
        parent = by_id[row.reply_to_message_id]
        uid = row.role == 'bot' ? parent&.fetch(:owner_uid) : row.user_uid
        next unless uid.to_i.positive? && (scope == 'topic' || uid == owner)
        branch = if parent && parent[:owner_uid] == uid
          parent
        else
          branches[row.message_id] = { root_id: row.message_id, owner_uid: uid,
            username: row.username&.first(64), messages: [] }.compact
        end
        by_id[row.message_id] = branch
        branch[:messages] << { id: row.message_id, reply_to: row.reply_to_message_id,
          role: row.role, msg: row.body&.first(240), truncated: (true if row.body.to_s.size > 240) }.compact
      end

      # Show each participant's latest branch before taking another from a busy sender.
      recent = branches.values.sort_by { |branch| -branch[:messages].last[:id] }
      first = recent.uniq { |branch| branch[:owner_uid] }
      mine, others = first.partition { |branch| branch[:owner_uid] == owner }
      (mine + others + (recent - first)).first(6).each do |branch|
        messages = branch[:messages]
        branch[:messages] = [messages.first, *messages.last(2)] if messages.size > 3
      end
    end
  end
end
