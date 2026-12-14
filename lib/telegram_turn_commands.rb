require 'timeout'
require_relative 'telegram_reply_controls'
require_relative 'telegram_pinned_activity'
require_relative 'telegram_group_mentions'

module TelegramTurnCommands
  COMMAND = %r{\A/(update_force|update|getpinned|setpinned)(?:@([A-Za-z0-9_]+))?(?:\s+([\s\S]*))?\z}i
  module_function

  def handle(bot, message)
    return false if message.edit_date || message.sender_chat || message.from.is_bot

    match = COMMAND.match(message.text.to_s)
    return false unless match

    command, username, argument = match.captures
    return false if username && !username.casecmp?(TelegramGroupMentions.bot_username(bot.api).to_s)

    # Polling serializes commands. Claim before changing a turn or calling Telegram.
    chat_id = message.chat.id
    return true if Message.exists?(chat_id: chat_id, message_id: message.message_id, role: 'user')

    Message.create!(chat_id: chat_id, message_id: message.message_id, role: 'user',
                    user_uid: message.from.id, message_thread_id: TelegramReplyControls.topic(message),
                    body: message.text, reply_to_message_id: message.reply_to_message&.message_id)
    body = if %w[update update_force].include?(command.downcase)
      correction(message, argument.to_s.strip, force: command.casecmp?('update_force'))
    else
      pin(bot, message, argument.to_s.strip, fresh: command.casecmp?('getpinned'))
    end
    reply(bot.api, message, body) if body
    true
  end

  def correction(message, text, force:)
    return 'Добавь уточнение после команды.' if text.empty?
    return 'Уточнение должно быть короче 2000 символов.' if text.length > 2000
    return 'В этом чате сейчас тихие часы.' if defined?(TelegramQuietHours) && TelegramQuietHours.quiet?(message)

    case TelegramReplyControls.correct(message, text, force: force)
    when :accepted
      force ? 'Прерываю текущий ответ и учитываю уточнение.' : 'Учту уточнение на следующем шаге.'
    when :limit
      'Для этого ответа уже принято пять уточнений.'
    else
      'У тебя нет активного ответа в этой теме.'
    end
  end

  def pin(bot, message, argument, fresh:)
    return 'Статус можно закрепить только в группе.' unless %w[group supergroup].include?(message.chat.type)

    uid = message.from.id
    admin = Settings.auth['super_admin_uids'].to_a.include?(uid) || User.exists?(uid: uid, role: 'admin')
    return 'Настроить статус может только администратор бота.' unless admin

    chat = Chat.find_by!(chat_id: message.chat.id)
    if !fresh && argument.casecmp?('off')
      TelegramPinnedActivity.configure(bot.api, chat, message_id: nil, thread_id: nil)
      return 'Обновление закреплённого статуса отключено.'
    end

    topic = TelegramReplyControls.topic(message)
    original = message.reply_to_message unless fresh
    if original && (original.from&.id != Settings.telegram['token'].split(':', 2).first.to_i ||
                    original.chat.id != chat.chat_id || TelegramReplyControls.topic(original) != topic)
      return 'Ответь на моё сообщение в этой теме или используй /getpinned.'
    end

    if original
      id = original.message_id
      unless original.text == TelegramPinnedActivity::IDLE
        Timeout.timeout(2) { bot.api.edit_message_text(chat_id: chat.chat_id, message_id: id, text: TelegramPinnedActivity::IDLE) }
      end
    else
      status = reply(bot.api, message, TelegramPinnedActivity::IDLE)
      id = status.respond_to?(:message_id) ? status.message_id : status&.dig('result', 'message_id') || status&.dig('message_id')
    end
    return 'Telegram не подтвердил создание статусного сообщения.' unless id.is_a?(Integer) && id.positive?

    TelegramPinnedActivity.configure(bot.api, chat, message_id: id, thread_id: topic)
    begin
      pinned = Timeout.timeout(2) do
        bot.api.pin_chat_message(chat_id: chat.chat_id, message_id: id, disable_notification: true)
      end
      return 'Закрепил статус бота. Отключить обновления: /setpinned off.' if pinned
    rescue StandardError => e
      LOGGER.debug "[chat=#{chat.chat_id}] Telegram pin unavailable: #{e.class}"
    end
    'Статус настроен. Закрепи его вручную, если у бота нет прав.'
  rescue StandardError => e
    LOGGER.warn "[chat=#{message.chat.id}] Telegram pinned activity setup failed: #{e.class}"
    'Не удалось настроить статус бота.'
  end

  def reply(api, message, text)
    topic = TelegramReplyControls.topic(message)
    result = Timeout.timeout(2) do
      api.send_message(chat_id: message.chat.id, text: text,
                       reply_parameters: { message_id: message.message_id },
                       **(topic ? { message_thread_id: topic } : {}))
    end
    Message.persist_bot_reply(chat_id: message.chat.id, body: text, response: result,
                              reply_to: message.message_id, message_thread_id: topic)
    result
  end
end
