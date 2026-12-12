require_relative 'telegram_rich_client'
require_relative 'telegram_reply_receipts'

# Keeps at most the latest cumulative answer. Only the progress timer writes
# to Telegram while the model is running; final delivery takes over afterward.
class TelegramLiveReply
  DRAFT_INTERVAL = 0.85
  DRAFT_REFRESH_INTERVAL = 20
  EDIT_INTERVAL = 1.0
  MIN_VISIBLE_CHARS = 4
  FIRST_PREVIEW_GRAPHEMES = 24
  THINKING_TEXT = 'Думаю…'.freeze

  attr_reader :message_id, :last_text, :rich_client, :delivery_error

  def initialize(api:, target:, origin:, clock:, send_draft:)
    @api = api
    @target = target
    @origin = origin
    @clock = clock
    @send_draft = send_draft
    @buffer_lock = Mutex.new
  end

  def offer(text)
    candidate = text.to_s.rstrip
    @buffer_lock.synchronize { @pending = candidate.empty? ? nil : candidate }
  end

  def published?
    @draft_visible || @message_id || @delivery_error
  end

  def preview_pending?
    !@preview_failed && @buffer_lock.synchronize { @pending && @pending.length >= MIN_VISIBLE_CHARS }
  end

  def abandon
    return unless @message_id

    deleted = Timeout.timeout(1) { @api.deleteMessage(chat_id: @target.fetch(:chat_id), message_id: @message_id) }
    return unless deleted

    TelegramReplyReceipts.discard_preview(@target.fetch(:chat_id), @origin, @message_id)
  rescue StandardError => e
    LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram live reply cleanup failed: #{e.class}"
  ensure
    close
  end

  # Returns true while the live preview owns the display.
  def flush(drafts:, rich:, thinking: false)
    text = @buffer_lock.synchronize { @pending }
    return false if @preview_failed
    return false unless drafts || rich

    text = nil if text && !published? && text.length < MIN_VISIBLE_CHARS
    active = @message_id || text
    return false unless active || thinking || @draft_visible

    snapshot = text.to_s
    snapshot = snapshot.each_grapheme_cluster.take(FIRST_PREVIEW_GRAPHEMES).join.rstrip if @last_text.to_s.empty?
    renew_draft = drafts && !@draft_failed && !@message_id && @last_draft_at &&
                  @clock.call - @last_draft_at >= DRAFT_REFRESH_INTERVAL
    return !!active if snapshot == @last_text && !renew_draft
    return !!active if update_delay.positive?

    if drafts && !@draft_failed && !@message_id && (text || @draft_visible)
      @next_update = @clock.call + DRAFT_INTERVAL
      if @send_draft.call(snapshot)
        LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram live reply started: draft" if !@draft_visible && !snapshot.empty?
        @last_draft_at = @clock.call
        @draft_visible = true
        @last_text = snapshot
        return !text.nil?
      end
      @draft_failed = true
    end
    return false unless rich && (active || thinking)

    @next_update = @clock.call + EDIT_INTERVAL
    write_group_preview(snapshot)
    true
  rescue TelegramRichClient::RateLimited => e
    @next_update = @clock.call + [e.retry_after || 1, EDIT_INTERVAL].max
    !!active
  rescue TelegramRichClient::Ambiguous => e
    # A lost acknowledgement on a new message can mean it is already visible.
    # Known-ID edits can still be reconciled by the authoritative final edit.
    @delivery_error = e unless @message_id || snapshot.empty?
    preview_failed(e)
  rescue StandardError => e
    preview_failed(e)
  end

  def close
    @rich_client&.close
  end

  def update_delay
    @next_update ? [@next_update - @clock.call, 0].max : 0
  end

  def can_finish_preview?
    !@preview_failed && !(@draft_failed && !@message_id)
  end

  def finish_group_frame(text)
    @next_update = @clock.call + EDIT_INTERVAL
    write_group_preview(text)
  end

  def finish_draft_frame(text)
    @next_update = @clock.call + DRAFT_INTERVAL
    @send_draft.call(text)
  end

  private

  def write_group_preview(snapshot)
    text = snapshot.empty? ? THINKING_TEXT : snapshot
    @rich_client ||= TelegramRichClient.new(token: Settings.telegram['token'], persistent: true)
    if @message_id
      @rich_client.edit_preview(chat_id: @target.fetch(:chat_id), message_id: @message_id, text: text)
    else
      response = @rich_client.send_preview(**@target, reply_to_message_id: @origin, text: text)
      id = response['message_id'] if response.is_a?(Hash)
      raise TelegramRichClient::Ambiguous, 'Live Telegram preview has no message ID' unless id.is_a?(Integer) && id.positive?

      @message_id = id
      @last_text = snapshot
      stage = snapshot.empty? ? 'thinking message' : 'message edit'
      LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram live reply started: #{stage}"
      TelegramReplyReceipts.record_preview(@target.fetch(:chat_id), @origin,
                                            @target.merge(message_id: id, reply_to_message_id: @origin, role: 'bot', body: text))
    end
    @last_text = snapshot
  end

  def preview_failed(error)
    @preview_failed = true
    LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram live reply preview failed: #{error.class}"
    false
  end
end
