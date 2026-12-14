require 'json'
require 'tzinfo'
require_relative 'telegram_reply_controls'
require_relative 'telegram_group_mentions'

module TelegramQuietHours
  DEFAULT_ZONE = 'Europe/Moscow'
  COMMAND = %r{\A/hours(?:@(?<username>[a-z0-9_]+))?(?:\s+(?<schedule>.*))?\z}i
  module_function

  def quiet?(message, now: Time.now)
    return false unless %w[group supergroup].include?(message.chat.type)

    schedule = read_schedule(message.chat.id)
    return false unless schedule

    local = TZInfo::Timezone.get(schedule.fetch('zone')).utc_to_local(now.getutc)
    minutes = local.hour * 60 + local.min
    start, finish = schedule.values_at('start', 'finish')
    start < finish ? (start...finish).cover?(minutes) : minutes >= start || minutes < finish
  end

  def handle(bot, message)
    return false unless %w[group supergroup].include?(message.chat.type) && !message.edit_date

    match = COMMAND.match(message.text.to_s)
    return false unless match
    if match[:username] && !match[:username].casecmp?(TelegramGroupMentions.bot_username(bot.api).to_s)
      return false
    end

    chat_id = message.chat.id
    return true if Message.exists?(chat_id: chat_id, message_id: message.message_id, role: 'user')

    topic = TelegramReplyControls.topic(message)
    Message.create!(chat_id: chat_id, message_id: message.message_id, role: 'user',
                    user_uid: message.from.id, message_thread_id: topic, body: message.text,
                    reply_to_message_id: message.reply_to_message&.message_id)
    body = update_schedule(chat_id, message.from.id, match[:schedule].to_s.strip)
    params = { chat_id: chat_id, text: body, reply_parameters: { message_id: message.message_id } }
    params[:message_thread_id] = topic if topic
    response = bot.api.send_message(**params)
    Message.persist_bot_reply(chat_id: chat_id, body: body, response: response,
                              reply_to: message.message_id, message_thread_id: topic)
    true
  end

  def update_schedule(chat_id, uid, value)
    unless Settings.auth['super_admin_uids'].to_a.include?(uid) || User.exists?(uid: uid, role: 'admin')
      return 'Тихие часы может настроить только администратор бота.'
    end

    chat = Chat.find(chat_id)
    return describe(read_schedule(chat_id)) if value.empty?
    if %w[off выкл].include?(value.downcase)
      chat.update!(quiet_hours: nil)
      return 'Тихие часы отключены.'
    end

    schedule = parse(value)
    return 'Использование: /hours 23:00-08:00 [Europe/Moscow], /hours off.' unless schedule

    chat.update!(quiet_hours: JSON.generate(schedule))
    describe(schedule)
  end

  def parse(value)
    interval, zone = value.split(/\s+/, 2)
    zone ||= DEFAULT_ZONE
    match = /\A(\d{1,2})(?::(\d{2}))?-(\d{1,2})(?::(\d{2}))?\z/.match(interval.to_s)
    return unless match

    hour_start, min_start, hour_finish, min_finish = match.captures.map(&:to_i)
    return unless hour_start < 24 && hour_finish < 24 && min_start < 60 && min_finish < 60

    start = hour_start * 60 + min_start
    finish = hour_finish * 60 + min_finish
    return if start == finish

    TZInfo::Timezone.get(zone)
    { 'start' => start, 'finish' => finish, 'zone' => zone }
  rescue TZInfo::InvalidTimezoneIdentifier
    nil
  end

  def read_schedule(chat_id)
    value = Chat.where(chat_id: chat_id).pick(:quiet_hours)
    JSON.parse(value) if value
  end

  def describe(schedule)
    return 'Тихие часы отключены.' unless schedule

    times = schedule.values_at('start', 'finish').map { |time| format('%02d:%02d', *time.divmod(60)) }
    "Тихие часы: #{times.join('–')} (#{schedule.fetch('zone')})."
  end
end
