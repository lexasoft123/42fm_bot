require 'concurrent-ruby'
require 'securerandom'
require 'timeout'
require_relative 'audio_attachment'

module TelegramReplyControls
  RETRY_TTL = 3600
  RETRY_LIMIT = 128
  CALLBACK = /\Aanswer:(stop|retry):([0-9a-f]{24})\z/
  CLEAR_MARKUP = { inline_keyboard: [].freeze }.freeze
  POOL = Concurrent::ThreadPoolExecutor.new(
    min_threads: 0, max_threads: 3, max_queue: 0, synchronous: true, fallback_policy: :abort
  )

  RetryEntry = Data.define(:source, :answer_id, :expires_at)

  class Turn
    attr_accessor :preview_id
    attr_reader :source, :token, :draft_id

    def initialize(source)
      @source = source
      @token = SecureRandom.hex(12)
      @draft_id = SecureRandom.random_number(2**31 - 1) + 1
      @state = Concurrent::AtomicReference.new(:running)
    end

    def stop!
      @state.compare_and_set(:running, :stopped)
    end

    def stopped?
      @state.get == :stopped
    end

    def running?
      @state.get == :running
    end

    def complete!
      @state.compare_and_set(:running, :complete)
    end

    def interrupt!
      @state.compare_and_set(:running, :interrupted) || @state.compare_and_set(:stopped, :interrupted)
    end

    def interrupted?
      @state.get == :interrupted
    end

    def checkpoint!
      throw :telegram_answer_stopped if stopped? || interrupted?
    end
  end

  @lock = Mutex.new
  @active = {}
  @retries = {}

  module_function

  def enabled?
    Settings.respond_to?(:telegram) && Settings.telegram&.fetch('reply_streaming', false) == true
  end

  def topic(message)
    message.message_thread_id if message.chat.type == 'private' || AudioAttachment.forum?(message)
  end

  def scope(message)
    [message.chat.id, topic(message)]
  end

  def start(source, retry_token: nil, &work)
    key = scope(source)
    turn, retry_entry = @lock.synchronize do
      if (current = @active[key])
        return :duplicate if !retry_token && current.source.message_id == source.message_id

        return :busy
      end
      if retry_token
        entry = @retries[retry_token]
        return :expired unless entry && entry.source.equal?(source) && entry.expires_at > Time.now
      end

      pending = Turn.new(source)
      @active[key] = pending
      [pending, @retries.delete(retry_token)]
    end
    POOL.post do
      work.call(turn)
    ensure
      @lock.synchronize { @active.delete(key) if @active[key].equal?(turn) }
      ActiveRecord::Base.connection_handler.clear_active_connections! if defined?(ActiveRecord::Base)
    end
    :started
  rescue Concurrent::RejectedExecutionError
    @lock.synchronize do
      @active.delete(key) if @active[key].equal?(turn)
      @retries[retry_token] = retry_entry if retry_entry
    end
    :busy
  end

  # Allow generation to hand its final result to the still-open delivery pool.
  # If the provider outlasts the grace period, persist a user-visible notice.
  def drain(seconds)
    POOL.shutdown
    return if POOL.wait_for_termination(seconds)

    interrupted = @lock.synchronize { @active.values.select(&:interrupt!) }
    interrupted.each do |turn|
      chat, thread = scope(turn.source)
      origin = turn.source.message_id
      text = 'Бот перезапустился во время подготовки ответа. Если ответ ещё нужен, повтори запрос.'
      if (id = turn.preview_id)
        attrs = { chat_id: chat, message_id: id, message_thread_id: thread, reply_to_message_id: origin,
                  role: 'bot', body: text }
        TelegramReplyReceipts.defer_final_edit(chat, origin, attrs, retry_after: 1)
      else
        BackgroundTask.create!(task_type: 'failure_notice', chat_id: chat,
                               params: { text: text, forum_thread_id: thread, reply_origin: origin }.to_json)
      end
    rescue StandardError => e
      LOGGER.error "Telegram interrupted reply recovery failed: #{e.class}"
    end
  end

  def retry_entry(token)
    @lock.synchronize do
      entry = @retries[token]
      entry if entry && entry.expires_at > Time.now
    end
  end

  def remember(turn, answer_id)
    @lock.synchronize do
      now = Time.now
      @retries.delete_if { |_, entry| entry.expires_at <= now }
      @retries[turn.token] = RetryEntry.new(turn.source, answer_id, now + RETRY_TTL)
      @retries.shift while @retries.size > RETRY_LIMIT
    end
  end

  def stop(message, user_id, token: nil)
    return false unless user_id

    @lock.synchronize do
      turn = @active[scope(message)]
      !!(turn && turn.source.from.id == user_id && (!token || turn.token == token) && turn.stop!)
    end
  end

  def stop_draft(update)
    return unless update.chat.type == 'private'

    @lock.synchronize do
      turn = @active[[update.chat.id, update.message_thread_id]]
      turn.stop! if turn && turn.source.from.id == update.chat.id && turn.draft_id == update.draft_id
    end
  end

  def markup(action, turn)
    label = action == :retry ? '↻ Повторить ответ' : '⏹ Остановить'
    { inline_keyboard: [[{ text: label, callback_data: "answer:#{action}:#{turn.token}" }]] }
  end

  def attach_retry(api, turn, answer_id)
    remember(turn, answer_id)
    Timeout.timeout(2) do
      api.edit_message_reply_markup(chat_id: turn.source.chat.id, message_id: answer_id,
                                    reply_markup: markup(:retry, turn))
    end
  rescue StandardError => e
    LOGGER.debug "Telegram reply controls unavailable: #{e.class}"
  end
end
