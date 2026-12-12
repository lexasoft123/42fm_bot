require 'timeout'
require 'concurrent-ruby'
require_relative 'telegram_rich_client'
require_relative 'telegram_live_reply'

# Shows Telegram progress during generation and schedules
# the reveal of the finalized reply off the update listener.
class TelegramReplyProgress
  TELEGRAM_TIMEOUT = 1
  TYPING_INTERVAL = 3.5
  THINKING_DRAFT_INTERVAL = 20 # Telegram drafts expire after 30 seconds.
  HEARTBEAT_TICK = 0.25
  FRAME_INTERVAL = 0.4
  FINAL_DRAFT_DWELL = 0.8
  MAX_DRAFT_SECONDS = 4.5
  MAX_DRAFT_UNITS = 4096
  FIRST_FRAME_GRAPHEMES = 5
  MIN_FRAME_STEP = 8
  MAX_PREVIEW_FRAMES = 9
  TOOL_STATUSES = {
    'google_search' => '🔎 Ищу в интернете…',
    'queue_web_search' => '🔎 Готовлю поиск…',
    'load_messages' => '📖 Читаю историю чата…',
    'weather' => '🌤 Проверяю погоду…',
    'generate_image' => '🖼 Готовлю запрос на изображение…',
    'compose_song' => '🎵 Готовлю запрос на песню…',
    'task_status' => '⏳ Проверяю статус задачи…'
  }.freeze
  DELIVERY_POOL = Concurrent::ThreadPoolExecutor.new(
    min_threads: 0, max_threads: 3, max_queue: 0, fallback_policy: :abort, synchronous: true
  )
  IN_FLIGHT = Concurrent::Map.new

  # Docker normally allows ten seconds between TERM and KILL. Give an accepted
  # preview time to finish its final edit and persist the Telegram receipt.
  def self.install_shutdown_hook
    at_exit do
      DELIVERY_POOL.shutdown
      LOGGER.warn('Telegram reply delivery drain timed out') unless DELIVERY_POOL.wait_for_termination(8)
    end
    Signal.trap('TERM') { exit }
  end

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
    @progress_lock = Mutex.new
    @live_reply = TelegramLiveReply.new(api: api, target: @target, origin: message_id, clock: @clock,
                                        send_draft: ->(text) { send_draft(:send_message_draft, text: text) })
  end

  attr_reader :live_reply

  def track
    call(:thinking)
    heartbeat = Concurrent::TimerTask.new(execution_interval: HEARTBEAT_TICK) { call }
    heartbeat.execute
    result = yield
    completed = true
    result
  ensure
    heartbeat&.shutdown
    # Finish any generation status update before the answer draft starts.
    @progress_lock.synchronize { @finished = true }
    if !completed
      @live_reply.abandon
    elsif !@live_reply.published?
      @live_reply.close
    end
  end

  def preview_answer(text)
    if text
      boundary = [protected_content_offset(text), text.index('<')].compact.min
      text = text[0...boundary] if boundary
      text = limit_draft_units(text)
    end
    @live_reply.offer(text)
  end

  def call(phase = nil)
    @tool_status = TOOL_STATUSES[phase] if phase && @private_chat
    return unless @progress_lock.try_lock

    begin
      return if @finished

      # Let an earlier reply finish animating before showing a new preview.
      busy = IN_FLIGHT.key?(@target.fetch(:chat_id))
      can_draft = draft_available? && !busy
      rich = !busy && rich_preview_enabled?
      if can_draft || rich
        return if phase ? @live_reply.preview_pending? : @live_reply.flush(drafts: can_draft, rich: rich)
      end
      status = @tool_status if can_draft && @api.respond_to?(:send_rich_message_draft)
      status_changed = status != @last_tool_status
      now = @clock.call
      interval = @thinking_draft_visible && !status_changed ? THINKING_DRAFT_INTERVAL : TYPING_INTERVAL
      return if !(status && status_changed) && @last_update && now - @last_update < interval

      @last_update = now
      @last_tool_status = status
      @thinking_draft_visible = can_draft && show_thinking_draft(status)
      return if @thinking_draft_visible

      Timeout.timeout(TELEGRAM_TIMEOUT) { @api.send_chat_action(**@target, action: 'typing') }
    rescue StandardError => e
      LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram typing failed: #{e.class}"
    ensure
      @progress_lock.unlock
    end
  end

  # A single animation per chat keeps edits ordered. If workers are busy,
  # the responder can deliver the final message immediately.
  def enqueue(reply)
    return false unless @message_id.is_a?(Integer) && @message_id.positive?

    chat_id = @target.fetch(:chat_id)
    frames = @live_reply.published? ? [] : render_frames(reply)
    if frames.empty? && !@live_reply.published?
      LOGGER.debug "[chat=#{chat_id}] Telegram reply preview skipped: no eligible prefix"
      return false
    end

    unless IN_FLIGHT.put_if_absent(chat_id, @message_id).nil?
      LOGGER.debug "[chat=#{chat_id}] Telegram reply preview skipped: chat already animating"
      return false
    end

    DELIVERY_POOL.post do
      LOGGER.debug "[chat=#{chat_id}] Telegram reply preview started: #{frames.size} prefixes"
      yield frames
    ensure
      IN_FLIGHT.delete(chat_id)
    end
  rescue Concurrent::RejectedExecutionError
    IN_FLIGHT.delete(chat_id)
    LOGGER.debug "[chat=#{chat_id}] Telegram reply preview skipped: workers busy"
    false
  end

  def pause(seconds = FRAME_INTERVAL)
    sleep seconds
  end

  # Reusing the draft ID lets the Telegram client animate appended characters.
  # The draft is temporary, so the sender still publishes the formatted reply.
  def reveal_draft(reply, frames)
    return false unless draft_available?
    return false if reply.encode(Encoding::UTF_16LE).bytesize / 2 > MAX_DRAFT_UNITS

    previews = protected_content_offset(reply) ? frames : frames + [reply]
    deadline = @clock.call + MAX_DRAFT_SECONDS
    acknowledged = 0
    previews.each_with_index do |preview, index|
      break unless DELIVERY_POOL.running?
      break if @clock.call >= deadline

      break unless send_draft(:send_message_draft, text: preview)

      acknowledged += 1
      pause(index == previews.length - 1 ? FINAL_DRAFT_DWELL : FRAME_INTERVAL)
    end
    LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram reply draft acknowledged: #{acknowledged}/#{previews.size}"
    acknowledged.positive?
  rescue StandardError => e
    LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram draft failed: #{e.class}"
    acknowledged.to_i.positive?
  end

  private

  def rich_preview_enabled?
    return false unless Settings.respond_to?(:telegram)

    settings = Settings.telegram
    settings['rich_messages'] && !settings['token'].to_s.empty?
  end

  def limit_draft_units(text)
    return text if text.encode(Encoding::UTF_16LE).bytesize <= MAX_DRAFT_UNITS * 2

    visible = +''
    units = 0
    text.each_grapheme_cluster do |cluster|
      units += cluster.encode(Encoding::UTF_16LE).bytesize / 2
      break if units > MAX_DRAFT_UNITS

      visible << cluster
    end
    visible
  end

  def draft_available?
    @private_chat && @message_id.is_a?(Integer) && @message_id.positive? && @api.respond_to?(:send_message_draft)
  end

  def show_thinking_draft(status)
    if status
      rich_message = { blocks: [{ type: 'thinking', text: status }] }
      return true if send_draft(:send_rich_message_draft, rich_message: rich_message)
    end
    send_draft(:send_message_draft, text: '')
  end

  def send_draft(method, **params)
    ack = Timeout.timeout(TELEGRAM_TIMEOUT) do
      @api.public_send(method, **@target, draft_id: @message_id, **params)
    end
    ack == true
  rescue StandardError => e
    LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram draft failed: #{e.class}"
    false
  end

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
