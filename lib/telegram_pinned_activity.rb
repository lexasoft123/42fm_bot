require 'concurrent-ruby'
require 'timeout'

class TelegramPinnedActivity
  IDLE = '🟢 Бот свободен.'.freeze
  DISABLED = '⚪ Этот статус бота больше не обновляется.'.freeze
  UPDATE_INTERVAL = 5
  # An in-flight heartbeat must finish before the old status is marked inactive.
  LOCKS = Concurrent::Map.new

  def self.for(api:, chat_id:, thread_id:)
    id = Chat.where(chat_id: chat_id, activity_pin_thread_id: thread_id).pick(:activity_pin_message_id)
    new(api, chat_id, thread_id, id) if id
  rescue ActiveRecord::ActiveRecordError => e
    LOGGER.debug "[chat=#{chat_id}] Telegram pinned activity unavailable: #{e.class}"
    nil
  end

  def self.configure(api, chat, message_id:, thread_id:)
    lock_for(chat.chat_id).synchronize do
      old_id = chat.activity_pin_message_id
      chat.update!(activity_pin_message_id: message_id, activity_pin_thread_id: thread_id)
      edit(api, chat.chat_id, old_id, DISABLED) if old_id && old_id != message_id
    end
  end

  def self.lock_for(chat_id)
    LOCKS.compute_if_absent(chat_id) { Mutex.new }
  end

  def self.edit(api, chat_id, message_id, text)
    Timeout.timeout(1) { api.edit_message_text(chat_id: chat_id, message_id: message_id, text: text) }
    true
  rescue StandardError => e
    LOGGER.debug "[chat=#{chat_id}] Telegram pinned activity edit failed: #{e.class}"
    false
  end

  def initialize(api, chat_id, thread_id, id)
    @api = api
    @chat_id = chat_id
    @thread_id = thread_id
    @id = id
  end

  def update(headline, now:)
    return if @text == headline || (@last_attempt && now - @last_attempt < UPDATE_INTERVAL)

    @last_attempt = now
    write(headline)
  end

  def finish
    write(IDLE) if @attempted_activity && @text != IDLE
  end

  private

  def write(text)
    self.class.lock_for(@chat_id).synchronize do
      return unless Chat.exists?(chat_id: @chat_id, activity_pin_message_id: @id, activity_pin_thread_id: @thread_id)

      @attempted_activity = true unless text == IDLE
      @text = text if self.class.edit(@api, @chat_id, @id, text)
    end
  rescue StandardError => e
    LOGGER.debug "[chat=#{@chat_id}] Telegram pinned activity edit failed: #{e.class}"
  end
end
