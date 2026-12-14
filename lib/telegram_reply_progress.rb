require 'timeout'
require 'concurrent-ruby'
require_relative 'telegram_rich_client'
require_relative 'telegram_live_reply'
require_relative 'telegram_tool_activity'
require_relative 'telegram_reply_controls'
require_relative 'telegram_pinned_activity'

# Shows Telegram progress during generation and schedules
# the reveal of the finalized reply off the update listener.
class TelegramReplyProgress
  TELEGRAM_TIMEOUT = 1
  TYPING_INTERVAL = 3.5
  THINKING_DRAFT_INTERVAL = 20 # Telegram drafts expire after 30 seconds.
  HEARTBEAT_TICK = 0.25
  THINKING_MESSAGE_DELAY = 0.75
  FRAME_INTERVAL = 0.4
  FINAL_DRAFT_DWELL = 0.8
  MAX_DRAFT_SECONDS = 4.5
  MAX_DRAFT_UNITS = 4096
  FIRST_FRAME_GRAPHEMES = 5
  MIN_FRAME_STEP = 8
  MAX_PREVIEW_FRAMES = 9
  MIN_LIVE_TAIL_GRAPHEMES = 16
  DELIVERY_POOL = Concurrent::ThreadPoolExecutor.new(
    min_threads: 0, max_threads: 3, max_queue: 0, fallback_policy: :abort, synchronous: true
  )
  IN_FLIGHT = Concurrent::Map.new

  # Docker normally allows ten seconds between TERM and KILL. Give an accepted
  # preview time to finish its final edit and persist the Telegram receipt.
  def self.install_shutdown_hook
    at_exit do
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 8
      TelegramReplyControls.drain(4)
      DELIVERY_POOL.shutdown
      LOGGER.warn('Telegram reply delivery drain timed out') unless DELIVERY_POOL.wait_for_termination([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
      unless TelegramReplyControls::POOL.wait_for_termination([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
        LOGGER.warn('Telegram interactive reply drain timed out')
      end
    end
    Signal.trap('TERM') { exit }
  end

  def self.delivering?(chat_id, message_id)
    message_id && IN_FLIGHT[chat_id] == message_id
  end

  def self.for(api:, message:, forum_chat:, turn: nil)
    return unless api && Settings.respond_to?(:telegram)

    settings = Settings.telegram
    return unless settings && settings['reply_streaming'] == true
    return unless %w[private group supergroup].include?(message.chat.type)

    private_chat = message.chat.type == 'private'
    thread_id = message.message_thread_id if private_chat || forum_chat
    new(api: api, chat_id: message.chat.id, message_id: message.message_id, thread_id: thread_id,
        private_chat: private_chat, turn: turn)
  end

  def initialize(api:, chat_id:, message_id:, thread_id:, private_chat: false, clock: nil, turn: nil)
    @api = api
    @target = { chat_id: chat_id }
    @target[:message_thread_id] = thread_id if thread_id
    @message_id = message_id
    @private_chat = private_chat
    @turn = turn
    @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    @progress_lock = Mutex.new
    @activity = TelegramToolActivity.new(thinking_text: TelegramLiveReply::THINKING_TEXT)
    @live_reply = TelegramLiveReply.new(api: api, target: @target, origin: message_id, clock: @clock,
                                        send_draft: method(:show_live_draft), turn: turn)
  end

  attr_reader :live_reply, :job_status_handed_off

  def track
    checkpoint!
    open_corrections
    @started_at = @clock.call
    @pinned_activity = TelegramPinnedActivity.for(api: @api, chat_id: @target[:chat_id],
                                                 thread_id: @target[:message_thread_id]) if @turn && !@private_chat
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
    @pinned_activity&.finish
    status = TelegramJobStatus.for_request(@target[:chat_id], @message_id)
    if status&.handoff(@api, live: @live_reply, thread_id: @target[:message_thread_id],
                       activity: @live_reply.last_status.presence || @activity.status.text)
      @job_status_handed_off = true
      @live_reply.relinquish_message
    elsif @turn&.interrupted?
      @live_reply.close
    elsif !completed
      @live_reply.abandon
    elsif !@live_reply.published?
      @live_reply.close
    end
  end

  def preview_answer(text)
    visible = text && visible_answer(text)
    if !@answer_preview_offered && visible && visible.strip.length >= TelegramLiveReply::MIN_VISIBLE_CHARS
      @answer_preview_offered = true
      LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram first answer prefix available"
    end
    @live_reply.offer(visible)
  end

  def checkpoint!
    @turn&.checkpoint!
    if @provider_stream_thread == Thread.current && @turn&.correction_pending?(force_only: true)
      throw :telegram_answer_corrected
    end
  end

  def open_corrections
    @turn&.open_corrections
  end

  def correction_pending?
    @turn&.correction_pending?
  end

  def finish_corrections
    @turn&.finish_corrections || []
  end

  def during_provider_request
    @provider_stream_thread = Thread.current
    yield
  ensure
    @provider_stream_thread = nil
  end

  def tool_started(name, id: name)
    @activity.start(name, id: id)
  end

  def tool_finished(name, outcome:, id: name)
    @activity.finish(name, outcome: outcome, id: id)
  end

  def call(phase = nil)
    return unless @progress_lock.try_lock

    begin
      return if @finished || (@turn && !@turn.running?)

      # Let an earlier reply finish animating before showing a new preview.
      busy = IN_FLIGHT.key?(@target.fetch(:chat_id))
      can_draft = draft_available? && !busy
      rich = !busy && rich_preview_enabled?
      now = @clock.call
      status = @activity.status
      if can_draft || rich
        if phase
          return if @live_reply.message_id || @live_reply.preview_pending?
        else
          thinking = rich && !@thinking_draft_visible && @started_at && now - @started_at >= THINKING_MESSAGE_DELAY
          return if @live_reply.flush(drafts: can_draft, rich: rich, thinking: thinking, status: status.text)
        end
      end
      return if @last_update && now - @last_update < heartbeat_interval(status)

      @last_update = now
      @thinking_draft_visible = can_draft && show_thinking_draft(status)
      return if @thinking_draft_visible

      Timeout.timeout(TELEGRAM_TIMEOUT) { @api.send_chat_action(**@target, action: 'typing') }
    rescue StandardError => e
      LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram typing failed: #{e.class}"
    ensure
      @pinned_activity&.update(status.headline, now: now) if status
      @progress_lock.unlock
    end
  end

  # A single animation per chat keeps edits ordered. If workers are busy,
  # the responder can deliver the final message immediately.
  def enqueue(reply, inline: false)
    return false unless @message_id.is_a?(Integer) && @message_id.positive?

    chat_id = @target.fetch(:chat_id)
    frames = @live_reply.published? ? live_finish_frames(reply) : render_frames(reply)
    if frames.empty? && !@live_reply.published?
      LOGGER.debug "[chat=#{chat_id}] Telegram reply preview skipped: no eligible prefix"
      return false
    end

    unless IN_FLIGHT.put_if_absent(chat_id, @message_id).nil?
      LOGGER.debug "[chat=#{chat_id}] Telegram reply preview skipped: chat already animating"
      return false
    end

    deliver = lambda do
      if @live_reply.message_id
        LOGGER.debug "[chat=#{chat_id}] Telegram final reply edit started"
      else
        LOGGER.debug "[chat=#{chat_id}] Telegram reply preview started: #{frames.size} prefixes"
      end
      if frames.empty? && DELIVERY_POOL.running? && wait_for_visible_preview?(reply)
        delay = @live_reply.update_delay
        pause(delay) if delay.positive? && delay <= TelegramLiveReply::EDIT_INTERVAL
      end
      yield frames
    ensure
      IN_FLIGHT.delete(chat_id)
    end
    if inline
      deliver.call
      true
    else
      DELIVERY_POOL.post(&deliver)
    end
  rescue Concurrent::RejectedExecutionError
    IN_FLIGHT.delete(chat_id)
    LOGGER.debug "[chat=#{chat_id}] Telegram reply preview skipped: workers busy"
    false
  end

  # Already outside Telegram's update listener. Keep this conversation's
  # turn until final delivery records its reply or journals a deferred edit.
  def deliver_in_order(reply, &delivery)
    enqueue(reply, inline: true, &delivery)
  end

  def pause(seconds = @private_chat ? FRAME_INTERVAL : TelegramLiveReply::EDIT_INTERVAL)
    sleep seconds
  end

  def finish_live_draft(frames)
    acknowledged = false
    frames.each do |frame|
      break unless DELIVERY_POOL.running?

      pause(@live_reply.update_delay)
      break unless DELIVERY_POOL.running? && @live_reply.finish_draft_frame(frame)

      acknowledged = true
    end
    pause(FINAL_DRAFT_DWELL) if acknowledged && DELIVERY_POOL.running?
  end

  # Reusing the draft ID lets the Telegram client animate appended characters.
  # The draft is temporary, so the sender still publishes the formatted reply.
  def reveal_draft(reply, frames)
    return false unless draft_available?
    return false if reply.encode(Encoding::UTF_16LE).bytesize / 2 > MAX_DRAFT_UNITS

    previews = (frames + [visible_answer(reply).rstrip]).uniq
    deadline = @clock.call + MAX_DRAFT_SECONDS
    acknowledged = 0
    previews.each_with_index do |preview, index|
      break unless DELIVERY_POOL.running?
      break if @clock.call >= deadline

      break unless show_live_draft(preview)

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

  def heartbeat_interval(status)
    return TYPING_INTERVAL unless @thinking_draft_visible

    status == @last_thinking_status ? THINKING_DRAFT_INTERVAL : TelegramLiveReply::DRAFT_INTERVAL
  end

  def wait_for_visible_preview?(reply)
    return true if @live_reply.message_id

    text = @live_reply.last_text
    text && !text.empty? && reply.start_with?(text)
  end

  # Let the native draft renderer finish revealing a verified continuation.
  def live_finish_frames(reply)
    return [] unless @live_reply.can_finish_draft?

    previous = @live_reply.last_text.to_s.grapheme_clusters
    visible = visible_answer(reply).grapheme_clusters
    return [] if previous.empty? || visible.take(previous.length) != previous

    remaining = visible.length - previous.length
    return [] unless remaining.positive?

    cuts = if remaining < MIN_LIVE_TAIL_GRAPHEMES
      [visible.length]
    else
      [previous.length + remaining.fdiv(2).ceil, visible.length]
    end
    cuts.map { |cut| visible.take(cut).join.rstrip }
        .uniq.reject { |frame| frame == @live_reply.last_text }
  end

  def visible_answer(text)
    boundary = [protected_content_offset(text), text.index('<')].compact.min
    limit_draft_units(boundary ? text[0...boundary] : text)
  end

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
    @private_chat && @message_id.is_a?(Integer) && @message_id.positive? &&
      (@api.respond_to?(:send_rich_message_draft) || @api.respond_to?(:send_message_draft))
  end

  def show_live_draft(text)
    return show_thinking_draft(@activity.status) if text.empty?

    send_reply_draft(blocks: [{ type: 'paragraph', text: text }], plain: text)
  end

  def show_thinking_draft(status)
    blocks = [{ type: 'thinking', text: status.headline }]
    blocks << { type: 'footer', text: status.steps.join("\n") } if status.steps.any?
    plain = status.headline == TelegramLiveReply::THINKING_TEXT ? '' : status.text
    return false unless send_reply_draft(blocks: blocks, plain: plain)

    @last_update = @clock.call
    @last_thinking_status = status
    @thinking_draft_visible = true
  end

  def send_reply_draft(blocks:, plain:)
    if @draft_mode != :plain && @api.respond_to?(:send_rich_message_draft)
      rich_message = { blocks: blocks, skip_entity_detection: true }
      acknowledged = send_draft(:send_rich_message_draft, rich_message: rich_message)
      # Once shown, keep the same renderer as well as the chat, topic and draft ID.
      @draft_mode = :rich if acknowledged
      return acknowledged if @draft_mode == :rich
    end
    return false unless @api.respond_to?(:send_message_draft)

    acknowledged = send_draft(:send_message_draft, text: plain)
    @draft_mode = :plain if acknowledged
    acknowledged
  end

  def send_draft(method, **params)
    draft_id = @turn ? @turn.draft_id : @message_id
    ack = Timeout.timeout(TELEGRAM_TIMEOUT) do
      @api.public_send(method, **@target, draft_id: draft_id, **params)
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
    return [] unless @private_chat && reply.is_a?(String) && reply.length.between?(1, TelegramRichClient::MAX_CHARS)

    characters = visible_answer(reply).grapheme_clusters
    return [characters.join] if characters.any? && characters.size <= FIRST_FRAME_GRAPHEMES && draft_available?
    return [] if characters.size <= FIRST_FRAME_GRAPHEMES

    remaining = characters.size - FIRST_FRAME_GRAPHEMES
    step = [(remaining.fdiv(MAX_PREVIEW_FRAMES)).ceil, MIN_FRAME_STEP].max
    (FIRST_FRAME_GRAPHEMES...characters.size).step(step).filter_map do |length|
      prefix = characters.first(length).join.rstrip
      prefix unless prefix.empty?
    end.uniq
  end
end
