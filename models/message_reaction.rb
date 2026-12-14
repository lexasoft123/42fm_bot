class MessageReaction < ActiveRecord::Base
  MAX_CONTEXT_ACTORS = 20
  MAX_REACTIONS_PER_ACTOR = 10

  # Keep empty snapshots so replays cannot restore a removed reaction.
  # Telegram update IDs resolve ties within the same second.
  REPLACE_NEWER = Arel.sql(<<~SQL.squish).freeze
    actor_data = excluded.actor_data,
    reaction_types = excluded.reaction_types,
    event_date = excluded.event_date,
    telegram_update_id = excluded.telegram_update_id
    WHERE excluded.event_date > message_reactions.event_date
      OR (excluded.event_date = message_reactions.event_date
          AND (excluded.telegram_update_id > message_reactions.telegram_update_id
               OR (excluded.telegram_update_id = 0 AND message_reactions.telegram_update_id = 0)))
  SQL

  def self.capture(update, messages:, update_id:)
    return unless update.date.is_a?(Integer) && update.date.positive?

    actor_key, actor_data = actor_for(update)
    return unless actor_key

    message_id = messages.order(:id).pick(:id)
    return unless message_id

    reaction_types = update.new_reaction.to_a.first(MAX_REACTIONS_PER_ACTOR).filter_map do |reaction|
      case reaction.type
      when 'emoji'
        { type: 'emoji', emoji: reaction.emoji } if reaction.emoji.to_s.length.between?(1, 32)
      when 'custom_emoji', 'paid'
        { type: reaction.type }
      end
    end
    upsert({ message_id: message_id, actor_key: actor_key, actor_data: (actor_data unless reaction_types.empty?),
             reaction_types: reaction_types.presence, event_date: update.date, telegram_update_id: update_id },
           unique_by: %i[message_id actor_key], on_duplicate: REPLACE_NEWER)
  end

  def self.for_context(chat_id, messages)
    return {} if messages.empty?

    allowed = Chat.where(chat_id: chat_id, authorized: true).arel.exists
    where(message_id: messages.map(&:id)).where(allowed).where.not(reaction_types: nil)
      .order(event_date: :desc, telegram_update_id: :desc, id: :desc)
      .limit(MAX_CONTEXT_ACTORS).group_by(&:message_id)
  end

  def context_entry
    { who: actor_data, types: reaction_types }
  end

  def self.actor_for(update)
    key, names = if (chat = update.actor_chat) && chat.id.is_a?(Integer) && !chat.id.zero?
      ["chat:#{chat.id}", { chat_title: display_value(chat.title) }]
    elsif (user = update.user) && user.id.is_a?(Integer) && user.id.positive?
      ["user:#{user.id}", { username: display_value(user.username), first_name: display_value(user.first_name),
                            last_name: display_value(user.last_name) }]
    end
    [key, names.compact.presence || { unknown: true }] if key
  end
  private_class_method :actor_for

  def self.display_value(text)
    text.to_s.gsub(/[[:cntrl:]]/, ' ').strip[0, 80].presence
  end
  private_class_method :display_value
end
