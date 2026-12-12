require 'timeout'
require 'concurrent-ruby'
require_relative 'telegram_rich_client'

# Keeps Telegram's typing indicator active during generation and schedules
# the reveal of the finalized reply off the update listener.
class TelegramReplyProgress
  TELEGRAM_TIMEOUT = 1
  TYPING_INTERVAL = 3.5
  HEARTBEAT_TICK = 1
  FRAME_INTERVAL = 0.4
  FINAL_DRAFT_DWELL = 0.8
  MAX_DRAFT_SECONDS = 4.5
  MAX_DRAFT_UNITS = 4096
  FIRST_FRAME_GRAPHEMES = 5
  MIN_FRAME_STEP = 8
  MAX_PREVIEW_FRAMES = 9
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
    new(api: api, chat_id: message.chat.id, message_id: message.message_id, thread_id: thread_id,
        private_chat: private_chat)
  end

  def initialize(api:, chat_id:, message_id:, thread_id:, private_chat: false, clock: nil)
    @api = api
    @target = { chat_id: chat_id }
    @target[:message_thread_id] = thread_id if thread_id
    @message_id = message_id
    @private_chat = private_chat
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

  def pause(seconds = FRAME_INTERVAL)
    sleep seconds
  end

  # Reusing the draft ID lets the Telegram client animate appended characters.
  # The draft is temporary, so the sender still publishes the formatted reply.
  def reveal_draft(reply, frames)
    return false unless @private_chat && @api.respond_to?(:send_message_draft)
    return false if reply.encode(Encoding::UTF_16LE).bytesize / 2 > MAX_DRAFT_UNITS

    previews = protected_content_offset(reply) ? frames : frames + [reply]
    deadline = @clock.call + MAX_DRAFT_SECONDS
    visible = false
    previews.each_with_index do |preview, index|
      break if @clock.call >= deadline

      ack = Timeout.timeout(TELEGRAM_TIMEOUT) do
        @api.send_message_draft(**@target, draft_id: @message_id, text: preview)
      end
      break unless ack == true

      visible = true
      pause(index == previews.length - 1 ? FINAL_DRAFT_DWELL : FRAME_INTERVAL)
    end
    visible
  rescue StandardError => e
    LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram draft failed: #{e.class}"
    visible == true
  end

  private

  # Avoid briefly revealing hidden content in plain or incomplete rich previews.
  def protected_content_offset(reply)
    reply.index(/\|\||!\[|<(?:details|tg-spoiler|tg-expandable-blockquote|img|audio|video)\b/i)
  end

  def render_frames(reply)
    return [] unless reply.is_a?(String) && reply.length.between?(8, TelegramRichClient::MAX_CHARS)

    boundary = protected_content_offset(reply) || reply.length
    characters = reply[0...boundary].grapheme_clusters
    return [] if characters.size <= FIRST_FRAME_GRAPHEMES

    remaining = characters.size - FIRST_FRAME_GRAPHEMES
    step = [(remaining.fdiv(MAX_PREVIEW_FRAMES)).ceil, MIN_FRAME_STEP].max
    (FIRST_FRAME_GRAPHEMES...characters.size).step(step).filter_map do |length|
      prefix = characters.first(length).join.rstrip
      prefix unless prefix.empty?
    end.uniq
  end
end
