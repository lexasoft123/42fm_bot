require_relative 'agent/error_reporter'
require_relative 'telegram_reply_controls'

module BotDispatcher
  module_function

  def dispatch(bot, update, radio: nil)
    case update
    when Telegram::Bot::Types::Message
      handle_message(bot, update, radio: radio)
    when Telegram::Bot::Types::CallbackQuery
      handle_callback(bot, update, radio: radio)
    when Telegram::Bot::Types::MessageGenerationStopped
      TelegramReplyControls.stop_draft(update) if TelegramReplyControls.enabled?
    when Telegram::Bot::Types::MessageReactionCountUpdated
      handle_reaction_count(update)
    when Telegram::Bot::Types::MessageReactionUpdated
      handle_reaction(update)
    else
      LOGGER.debug "[BotDispatcher] ignored update class #{update.class}"
    end
  end

  # CallbackHandler has no top-level rescue; a failed edit/send there used to
  # escape bot.listen and bounce the whole loop through the crash-retry.
  def handle_callback(bot, query, radio: nil)
    if (control = TelegramReplyControls::CALLBACK.match(query.data.to_s))
      handle_answer_control(bot, query, control[1], control[2], radio: radio)
      return
    end
    AdminMenu::CallbackHandler.handle(bot, query)
  rescue => e
    chat_id = (query.message&.chat&.id rescue nil) || '?'
    LOGGER.error "[chat=#{chat_id}] BotDispatcher#handle_callback: #{e.class}: #{e.message}\n\t#{e.backtrace&.first(5)&.join("\n\t")}"
    Agent::ErrorReporter.report(chat_id: chat_id == '?' ? nil : chat_id,
                                source: 'bot_dispatcher.callback', error: e)
  end

  def handle_answer_control(bot, query, action, token, radio:)
    message = query.message
    uid = query.from&.id
    if !TelegramReplyControls.enabled? || !uid || !message.is_a?(Telegram::Bot::Types::Message)
      status = :expired
    elsif action == 'stop'
      status = TelegramReplyControls.stop(message, uid, token: token) ? :stopped : :expired
    elsif (entry = TelegramReplyControls.retry_entry(token)) &&
          entry.answer_id == message.message_id && entry.source.from.id == uid &&
          TelegramReplyControls.scope(entry.source) == TelegramReplyControls.scope(message) && authorized?(entry.source)
      status = TelegramReplyControls.start(entry.source, retry_token: token) do |turn|
        MessageResponder.new(bot: bot, message: entry.source, radio: radio, retrying: true).retry_answer(turn)
      end
    else
      status = :expired
    end

    bot.api.answer_callback_query(callback_query_id: query.id, text: {
      expired: 'Этот ответ недоступен для этого действия.', stopped: 'Останавливаю…',
      busy: 'Бот уже отвечает. Попробуй чуть позже.', started: 'Готовлю новый ответ…'
    }.fetch(status))
  end

  # Authoritative aggregate: Telegram periodically sends the total reaction
  # count per message. Overwrites (never increments) — self-heals any drift
  # the best-effort per-user delta path accumulates.
  def handle_reaction_count(update)
    return unless reaction_authorized?(update)
    count = update.reactions.to_a.sum(&:total_count)
    ActiveRecord::Base.connection_pool.with_connection do
      Message.where(chat_id: update.chat.id, message_id: update.message_id)
             .update_all(reactions_count: count)
    end
  rescue => e
    LOGGER.warn "[chat=#{update.chat.id rescue '?'}] handle_reaction_count: #{e.class}: #{e.message}"
    Agent::ErrorReporter.report(chat_id: (update.chat.id rescue nil),
                                source: 'bot_dispatcher.reaction_count', error: e)
  end

  # Per-user delta (needs the bot to be a group admin to be delivered).
  # new_reaction/old_reaction are the user's FULL current/previous reaction
  # sets (Telegram coalesces), so the size diff is the per-user delta:
  # swap 👍→❤️ = 0, add a 2nd = +1, remove all = -size. `user` can be nil
  # (anonymous actor_chat) — we only need the delta, not the identity.
  # Best-effort, never authoritative; reconciled by handle_reaction_count.
  def handle_reaction(update)
    return unless reaction_authorized?(update)
    delta = update.new_reaction.to_a.size - update.old_reaction.to_a.size
    return if delta.zero?
    ActiveRecord::Base.connection_pool.with_connection do
      Message.where(chat_id: update.chat.id, message_id: update.message_id)
             .update_all(['reactions_count = MAX(0, reactions_count + ?)', delta])
    end
  rescue => e
    LOGGER.warn "[chat=#{update.chat.id rescue '?'}] handle_reaction: #{e.class}: #{e.message}"
    Agent::ErrorReporter.report(chat_id: (update.chat.id rescue nil),
                                source: 'bot_dispatcher.reaction', error: e)
  end

  # Reaction updates carry no `from`/chat-type, so the message-oriented
  # authorized? (super-admin private-chat shortcut included) doesn't apply.
  def reaction_authorized?(update)
    Chat.where(chat_id: update.chat.id, authorized: true).exists?
  end

  def handle_message(bot, message, radio: nil)
    return unless message.from
    chat_id = message.chat.id
    msg_text = message.text || message.caption
    LOGGER.debug "[chat=#{chat_id}] @#{message.from.username}: #{msg_text}"
    LOGGER.debug "[chat=#{chat_id}] chat_seen: title=#{message.chat.title.inspect} type=#{message.chat.type}"

    unless authorized?(message)
      # Not a blanket silent drop anymore: a /start in an unauthorized
      # PRIVATE chat files an access request (super-admins get ✅/❌
      # buttons). Everything else keeps the historical silence.
      AccessRequest.maybe_handle(bot, message)
      # Groups never file access requests (authorizing a group stays a
      # deliberate /admin menu act) — but without a chats row an unauthorized
      # group can never even SURFACE in the menu, so it could never be
      # authorized there (only via config-seed + restart). Record it silently:
      # no admin notification, authorized stays false (touch_seen only sets
      # authorized=false on brand-new rows, so it never flips an existing one).
      # Skip private chats: AccessRequest already owns their row (via /start),
      # and recording every unauthorized DM would be a chats-table growth vector.
      # Runs AFTER AccessRequest so the /start anti-spam `already_filed` check
      # still sees the pre-existing state, not a row we just created.
      if message.chat.type != 'private'
        Chat.touch_seen(chat_id, title: Chat.label_from_telegram(message.chat), type: message.chat.type) rescue nil
      end
      return
    end

    # label_from_telegram instead of bare .title: private chats have no
    # title, only first/last name + username — without this their rows
    # never get a usable label in the admin menu.
    Chat.touch_seen(chat_id, title: Chat.label_from_telegram(message.chat), type: message.chat.type) rescue nil
    if !message.edit_date && TelegramReplyControls.enabled? && msg_text.to_s.match?(/\A\/stop\s*\z/i)
      topic = TelegramReplyControls.topic(message)
      # The listener serializes incoming updates. Claim the command durably
      # before touching a turn, so a replay cannot stop a later generation.
      return if Message.exists?(chat_id: chat_id, message_id: message.message_id, role: 'user')

      Message.create!(chat_id: chat_id, message_id: message.message_id, role: 'user',
                      user_uid: message.from.id, message_thread_id: topic, body: msg_text,
                      reply_to_message_id: message.reply_to_message&.message_id)
      stopped = TelegramReplyControls.stop(message, message.from.id)
      body = stopped ? 'Останавливаю…' : 'У тебя нет активного ответа в этой теме.'
      params = { chat_id: chat_id, text: body, reply_parameters: { message_id: message.message_id } }
      params[:message_thread_id] = topic if topic
      response = bot.api.send_message(**params)
      Message.persist_bot_reply(chat_id: chat_id, body: body, response: response,
                                reply_to: message.message_id, message_thread_id: topic)
      return
    end
    MessageResponder.new({ bot: bot, message: message, radio: radio, async_ai: TelegramReplyControls.enabled? || (Settings.respond_to?(:chat_gpt) && Settings.chat_gpt&.fetch('parallel_reads', false)) }).respond
  rescue => e
    # Localise per-message faults so one bad update doesn't bounce the entire
    # bot.listen loop into the outer 5s retry-from-scratch cycle. MessageResponder
    # has its own internal rescue, but construction itself (e.g. user save) can
    # raise before that fires.
    LOGGER.error "[chat=#{message.chat.id rescue '?'}] BotDispatcher#handle_message: #{e.class}: #{e.message}\n\t#{e.backtrace&.first(5)&.join("\n\t")}"
    Agent::ErrorReporter.report(chat_id: (message.chat.id rescue nil),
                                source: 'bot_dispatcher.message', error: e)
  end

  # Super-admin private chats bypass the chats-table allowlist so /admin works
  # even when the row doesn't exist yet (first-time deploy of super_admin_uids)
  # AND can never be locked out of the menu by a misclick.
  def authorized?(message)
    super_admins = Settings.auth['super_admin_uids'].to_a
    if super_admins.include?(message.from&.id) && message.chat.type == 'private'
      return true
    end
    Chat.where(chat_id: message.chat.id, authorized: true).exists?.tap do |ok|
      LOGGER.warn "[chat=#{message.chat.id}] unauthorized chat" unless ok
    end
  end
end
