require 'timeout'
require 'concurrent-ruby'
require_relative 'telegram_rich_client'

# Keeps Telegram's typing indicator active during generation and schedules
# the reveal of the finalized reply off the update listener.
class TelegramReplyProgress
  TELEGRAM_TIMEOUT = 1
  TYPING_INTERVAL = 3.5
  HEARTBEAT_TICK = 1
  FRAME_INTERVAL = 0.8
  DELIVERY_POOL = Concurrent::ThreadPoolExecutor.new(
    min_threads: 0, max_threads: 3, max_queue: 0, fallback_policy: :abort, synchronous: true
  )
  IN_FLIGHT = Concurrent::Map.new

  def self.delivering?(chat_id, message_id)
    message_id && IN_FLIGHT[chat_id] == message_id
  end

  def self.for(api:, message:, forum_chat:)
    return unless api && Settings.respond_to?(:telegram)

    settings = Settings.telegram
    return unless settings && settings['reply_streaming'] == true
    return unless %w[private group supergroup].include?(message.chat.type)

    private_chat = message.chat.type == 'private'
    thread_id = message.message_thread_id if private_chat || forum_chat
    new(api: api, chat_id: message.chat.id, message_id: message.message_id, thread_id: thread_id)
  end

  def initialize(api:, chat_id:, message_id:, thread_id:, clock: nil)
    @api = api
    @target = { chat_id: chat_id }
    @target[:message_thread_id] = thread_id if thread_id
    @message_id = message_id
    @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    @typing_lock = Mutex.new
  end

  def track
    call(:thinking)
    heartbeat = Concurrent::TimerTask.new(execution_interval: HEARTBEAT_TICK) { call(:thinking) }
    heartbeat.execute
    yield
  ensure
    heartbeat&.shutdown
    # Finish an in-flight typing request before sending the reply that clears it.
    @typing_lock.synchronize { @finished = true }
  end

  def call(_phase)
    return unless @typing_lock.try_lock

    begin
      return if @finished

      now = @clock.call
      return if @last_update && now - @last_update < TYPING_INTERVAL

      @last_update = now
      Timeout.timeout(TELEGRAM_TIMEOUT) { @api.send_chat_action(**@target, action: 'typing') }
    rescue StandardError => e
      LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram typing failed: #{e.class}"
    ensure
      @typing_lock.unlock
    end
  end

  # A single animation per chat keeps edits ordered. If workers are busy,
  # the responder can deliver the final message immediately.
  def enqueue(reply)
    return false unless @message_id.is_a?(Integer) && @message_id.positive?

    frames = render_frames(reply)
    return false if frames.empty?

    chat_id = @target.fetch(:chat_id)
    return false unless IN_FLIGHT.put_if_absent(chat_id, @message_id).nil?

    DELIVERY_POOL.post do
      yield frames
    ensure
      IN_FLIGHT.delete(chat_id)
    end
  rescue Concurrent::RejectedExecutionError
    IN_FLIGHT.delete(chat_id)
    false
  end

  def pause
    sleep FRAME_INTERVAL
  end

  private

  def render_frames(reply)
    return [] unless reply.is_a?(String) && reply.length.between?(8, TelegramRichClient::MAX_CHARS)

    # Keep spoiler content and rich media out of incomplete Markdown frames.
    boundary = reply.index(/\|\||!\[|<(?:details|tg-spoiler|tg-expandable-blockquote|img|audio|video)\b/i) || reply.length
    characters = reply[0...boundary].grapheme_clusters
    [1, 2, 3].filter_map do |step|
      length = characters.size * step / 4
      prefix = characters.first(length).join.rstrip
      prefix unless prefix.empty?
    end.uniq
  end
end
