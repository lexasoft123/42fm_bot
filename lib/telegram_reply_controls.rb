require 'concurrent-ruby'
require 'securerandom'
require_relative 'audio_attachment'

module TelegramReplyControls
  MAX_ACTIVE = 20
  MAX_OUTSTANDING = 67
  POOL = Concurrent::ThreadPoolExecutor.new(
    min_threads: 0, max_threads: MAX_ACTIVE, max_queue: MAX_OUTSTANDING, fallback_policy: :abort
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

  class Scheduler
    Entry = Struct.new(:turn, :work, :started)

    def initialize(pool)
      @pool = pool
      @lock = Mutex.new
      @changed = ConditionVariable.new
      @entries = {}
      @accepting = true
    end

    def start(key, source, &work)
      id = [key, source.message_id]
      entry, waiting = @lock.synchronize do
        return :unavailable unless @accepting
        return :duplicate if @entries.key?(id)
        return :full if @entries.size >= MAX_OUTSTANDING

        waiting = @entries.keys.any? { |scope, _| scope == key }
        entry = @entries[id] = Entry.new(Turn.new(source), work, false)
        [entry, waiting]
      end
      return :queued if waiting

      submit(id, entry) ? :started : :unavailable
    end

    def stop(key, user_id, target: nil)
      @lock.synchronize do
        match = @entries.to_a.reverse_each.find do |(scope, _), item|
          scope == key && item.turn.source.from.id == user_id && item.turn.running? &&
            (target ? matches_target?(item.turn, target) : item.started)
        end
        !!match&.last&.turn&.stop!
      end
    end

    def correct(key, user_id, text, force:, target: nil)
      @lock.synchronize do
        _, entry = @entries.find do |(scope, _), item|
          scope == key && item.started && item.turn.source.from.id == user_id &&
            (!target || matches_target?(item.turn, target))
        end
        entry ? entry.turn.correct(text, force: force) : :inactive
      end
    end

    def drain(seconds)
      deadline = monotonic_time + seconds
      interrupted = @lock.synchronize do
        @accepting = false
        until @entries.empty?
          remaining = deadline - monotonic_time
          break unless remaining.positive?

          @changed.wait(@lock, remaining)
        end
        @entries.values.filter_map { |entry| entry.turn if entry.turn.interrupt! }
      end
      @pool.shutdown
      @pool.wait_for_termination([deadline - monotonic_time, 0].max)
      interrupted
    end

    private

    def submit(id, entry)
      @pool.post do
        run = @lock.synchronize { entry.started = !entry.turn.interrupted? }
        entry.work.call(entry.turn) if run
      ensure
        begin
          ActiveRecord::Base.connection_handler.clear_active_connections! if defined?(ActiveRecord::Base)
        ensure
          finish(id)
        end
      end
    rescue Concurrent::RejectedExecutionError
      finish(id)
      false
    end

    def finish(id)
      ready = @lock.synchronize do
        @entries.delete(id)
        @changed.broadcast
        @entries.find { |(scope, _), entry| scope == id.first && !entry.turn.interrupted? }
      end
      submit(*ready) if ready
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def matches_target?(turn, target)
      target == turn.source.message_id || target == turn.preview_id
    end
  end

  SCHEDULER = Scheduler.new(POOL)

  module_function

  def enabled?
    Settings.respond_to?(:telegram) && Settings.telegram&.fetch('reply_streaming', false) == true
  end

  def topic(message)
    message.message_thread_id if message.chat&.type == 'private' || AudioAttachment.forum?(message)
  end

  def scope(message)
    [message.chat.id, topic(message)]
  end

  def start(source, &work)
    scheduler.start(scope(source), source, &work)
  end

  def scheduler
    SCHEDULER
  end

  # Allow generation to hand its final result to the still-open delivery pool.
  # If the provider outlasts the grace period, persist a user-visible notice.
  def drain(seconds)
    scheduler.drain(seconds).each do |turn|
      chat, thread = scope(turn.source)
      origin = turn.source.message_id
      job_status = TelegramJobStatus.for_request(chat, origin)
      next if job_status&.jobs&.exists?

      text = 'Бот перезапустился. Если ответ ещё нужен, повтори запрос.'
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
    scheduler.correct(scope(message), message.from.id, text, force: force,
                      target: message.reply_to_message&.message_id)
  end

  def stop(message, user_id)
    return false unless user_id

    scheduler.stop(scope(message), user_id, target: message.reply_to_message&.message_id)
  end
end
