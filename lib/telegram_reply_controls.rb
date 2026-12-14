require 'concurrent-ruby'
require 'securerandom'
require_relative 'audio_attachment'

module TelegramReplyControls
  POOL = Concurrent::ThreadPoolExecutor.new(
    min_threads: 0, max_threads: 3, max_queue: 0, synchronous: true, fallback_policy: :abort
  )

  class Turn
    attr_accessor :preview_id
    attr_reader :source, :draft_id

    def initialize(source)
      @source = source
      @draft_id = SecureRandom.random_number(2**31 - 1) + 1
      @state = Concurrent::AtomicReference.new(:running)
      @correction_lock = Mutex.new
      @corrections = []
      @correction_count = 0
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

    def open_corrections
      @correction_lock.synchronize { @accepting_corrections = running? }
    end

    def correct(text, force:)
      @correction_lock.synchronize do
        return :inactive unless @accepting_corrections && running?
        return :limit if @correction_count >= 5

        @corrections << text
        @force_correction ||= force
        @correction_count += 1
        :accepted
      end
    end

    def correction_pending?(force_only: false)
      @correction_lock.synchronize do
        running? && (force_only ? @force_correction : @corrections.any?)
      end
    end

    # Close acceptance atomically when there is nothing left to incorporate.
    def finish_corrections
      @correction_lock.synchronize do
        pending, @corrections = @corrections, []
        @force_correction = false
        @accepting_corrections = false if pending.empty?
        pending
      end
    end

    def checkpoint!
      throw :telegram_answer_stopped if stopped? || interrupted?
    end
  end

  @lock = Mutex.new
  @active = {}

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

  def start(source, &work)
    key = scope(source)
    turn = @lock.synchronize do
      if (current = @active[key])
        return :duplicate if current.source.message_id == source.message_id

        return :busy
      end

      @active[key] = Turn.new(source)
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

  def correct(message, text, force:)
    @lock.synchronize do
      turn = @active[scope(message)]
      return :inactive unless turn && turn.source.from.id == message.from.id

      turn.correct(text, force: force)
    end
  end

  def stop(message, user_id)
    return false unless user_id

    @lock.synchronize do
      turn = @active[scope(message)]
      !!(turn && turn.source.from.id == user_id && turn.stop!)
    end
  end
end
