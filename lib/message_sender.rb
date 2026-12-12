require './lib/reply_markup_formatter'
require './lib/app_configurator'
require_relative 'telegram_reply_progress'
require_relative 'task_handlers/task_delivery_errors'

class MessageSender
  MAX_PREVIEW_SECONDS = 4.5
  MAX_EDIT_COOLDOWN_SECONDS = 5

  attr_reader :bot
  attr_reader :text
  attr_reader :chat
  attr_reader :answers
  attr_reader :logger
  attr_reader :delivery_error
  attr_reader :preview_receipt
  attr_reader :delivered_text

  def initialize(options)
    @bot = options[:bot]
    @api = @bot.api
    @text = options[:text]
    @chat = options[:chat]
    @answers = options[:answers]
    @reply_to_message_id = options[:reply_to_message_id]
    @message_thread_id = options[:message_thread_id]
    @rich_client = options[:rich_client]   # injectable for tests
    @logger = LOGGER
  end

  # Sends `text`, preferring Telegram Rich Messages (Bot API 10.1) — the LLM
  # already emits GitHub-Flavored Markdown. A definite rich rejection can
  # fall back to classic sendMessage.
  # Returns the first message_id either way (persistence contract unchanged).
  def send
    @delivery_error = nil
    if rich_enabled?
      # outcome: Integer message_id (sent), :sent (delivered but no usable id /
      # ambiguous → suppress classic to avoid a duplicate), or nil (rejected →
      # fall through to the classic path below).
      outcome = try_rich_send
      return outcome.is_a?(Integer) ? outcome : nil unless outcome.nil?
    end

    first_id = nil
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    split_text(text).each do |chunk|
      resp = send_chunk(chunk)
      first_id ||= extract_message_id(resp)
    end
    took_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round

    logger.debug "#{self.class.name}#send: '#{text.slice(0, 80)}' to #{chat.title} took=#{took_ms}ms"
    first_id
  ensure
    @rich_client.close if @rich_client.respond_to?(:close)
  end

  def send_animated(progress, frames)
    live = progress.live_reply if progress.respond_to?(:live_reply)
    if live&.published?
      @delivery_error = live.delivery_error
      return if @delivery_error
      unless live.message_id
        progress.finish_live_draft(frames)
        return send
      end

      @rich_client = live.rich_client
      @delivered_text = live.last_text.to_s.empty? ? TelegramLiveReply::THINKING_TEXT : live.last_text
      return finalize_preview(live.message_id, progress, frames, live: live)
    end
    return send if progress.reveal_draft(text, frames)
    return send unless rich_enabled?

    @delivery_error = nil
    sent_id = try_rich_send(frames.first)
    if sent_id.nil?
      logger.debug "[chat=#{chat.id}] Telegram reply preview skipped: first message rejected"
      return send
    end
    unless sent_id.is_a?(Integer)
      @delivery_error ||= TelegramRichClient::Ambiguous.new('Telegram reply preview has no message ID')
      return nil
    end

    @delivered_text = frames.first
    finalize_preview(sent_id, progress, frames.drop(1))
  ensure
    @rich_client.close if @rich_client.respond_to?(:close)
  end

  def finalize_preview(sent_id, progress, frames, live: nil)
    begin
      if live
        cooldown = live.edit_cooldown.ceil
        if cooldown.positive?
          wait_for_edit_limit(progress, TelegramRichClient::RateLimited.new(cooldown))
        else
          reveal_live_group_tail(progress, live, frames)
        end
      else
        rate_limit = reveal_intermediate_frames(sent_id, progress, frames)
        rate_limit ? wait_for_edit_limit(progress, rate_limit) : progress.pause
      end
      edit_final_reply(sent_id, progress)
      @delivered_text = text
    rescue TelegramRichClient::Uneditable => e
      replacement = try_rich_send(text, recover_formatting: true)
      if replacement.is_a?(Integer)
        @preview_receipt = [sent_id, @delivered_text]
        @delivered_text = text
        return replacement
      end
      @delivery_error ||= e
    rescue TelegramRichClient::Error => e
      @delivery_error = e
    end
    sent_id
  end
  private :finalize_preview

  def reveal_live_group_tail(progress, live, frames)
    return if frames.empty? || live.update_delay > TelegramLiveReply::EDIT_INTERVAL

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + MAX_PREVIEW_SECONDS
    logger.debug "[chat=#{chat.id}] Telegram live reply finishing preview: #{frames.size} updates"
    frames.each do |frame|
      break unless TelegramReplyProgress::DELIVERY_POOL.running?

      delay = live.update_delay
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) + delay >= deadline

      progress.pause(delay)
      break unless TelegramReplyProgress::DELIVERY_POOL.running?

      live.finish_group_frame(frame)
      @delivered_text = frame
    end
    progress.pause(live.update_delay) if TelegramReplyProgress::DELIVERY_POOL.running?
  rescue TelegramRichClient::RateLimited => e
    wait_for_edit_limit(progress, e)
  rescue TelegramRichClient::Error => e
    logger.debug "[chat=#{chat.id}] Telegram live reply finishing preview skipped: #{e.class}"
  end
  private :reveal_live_group_tail

  def send_sticker
    bot.api.sendChatAction(chat_id: chat.id, action: 'typing')
    bot.api.sendSticker(**media_params(sticker: text))
  end

  # Returns the raw Telegram response on success, or nil when the send
  # failed (the rescue path sends a fallback text, not an image — callers
  # must not persist that as a `[картинка]` row).
  def send_image
    if text =~ /[.]gif/
      logger.debug "#{self.class.name}#send_image: document #{text}"
      @api.sendDocument(**media_params(document: text))
    else
      logger.debug "#{self.class.name}#send_image: photo #{text}"
      @api.sendPhoto(**media_params(photo: text))
    end

  rescue => e
    logger.error e.message + "\n\t" + e.backtrace.first(10).join("\n\t")
    @api.sendMessage(chat_id: chat.id, text: 'ебучий гугл!!11')
    nil
  end

  private

  # Rich Messages are attempted only when the feature flag is on, a token is
  # configured, and the message carries no reply keyboard (rich reply_markup is
  # a dead path here — no caller passes `answers:` — so classic handles it).
  # The respond_to? guard tolerates minimal Settings stubs (bare OpenStruct/{}
  # with no `telegram` key) that some tests leave in place — falls back cleanly.
  def rich_enabled?
    return false if @answers
    return false unless Settings._settings.respond_to?(:telegram)
    tg = Settings.telegram
    !!(tg && tg['rich_messages'] && !tg['token'].to_s.empty?)
  rescue StandardError
    false
  end

  # Returns an Integer message_id (sent, id known), :sent (delivered but no
  # usable id, OR ambiguous transport state — caller must NOT fall back, to
  # avoid a duplicate), or nil (rejected/not-sent → caller falls back to
  # classic). `text` is sent RAW: Rich Markdown natively handles **bold**,
  # tables and snake_case, so sanitize_markdown (a legacy workaround) is skipped.
  def try_rich_send(markdown = text, recover_formatting: false)
    target = { chat_id: chat.id, message_thread_id: @message_thread_id, reply_to_message_id: @reply_to_message_id }
    result = begin
      rich_client.send_rich(**target, markdown: markdown)
    rescue TelegramRichClient::FormattingRejected
      raise unless recover_formatting

      rich_client.send_literal(**target, text: markdown)
    end
    id = result.is_a?(Hash) ? result['message_id'] : nil
    logger.debug "#{self.class.name}#send: rich=ok id=#{id} to #{chat.title}"
    id.is_a?(Integer) ? id : :sent   # ok:true but no id → delivered; don't re-send
  rescue TelegramRichClient::Rejected => e
    logger.warn "#{self.class.name}#send: rich=fallback reason=#{e.message}"
    nil
  rescue StandardError => e
    # Maybe delivered — suppress the classic fallback so we don't duplicate.
    logger.warn "#{self.class.name}#send: rich=ambiguous no-fallback reason=#{e.class}"
    @delivery_error = e
    :sent
  end

  def edit_reply(message_id, markdown)
    rich_client.edit_rich(chat_id: chat.id, message_id: message_id, markdown: markdown)
  end

  def reveal_intermediate_frames(message_id, progress, frames)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + MAX_PREVIEW_SECONDS
    frames.each do |frame|
      break unless TelegramReplyProgress::DELIVERY_POOL.running?
      progress.pause
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      edit_reply(message_id, frame)
      @delivered_text = frame
    rescue TelegramRichClient::RateLimited => e
      logger.debug "[chat=#{chat.id}] Telegram reply preview edits rate limited"
      return e
    rescue TelegramRichClient::FormattingRejected
      logger.debug "[chat=#{chat.id}] Telegram rejected formatting in a reply preview"
      next
    rescue TelegramRichClient::Error => e
      logger.debug "[chat=#{chat.id}] Telegram reply preview edits stopped: #{e.class}"
      break
    end
    nil
  end

  def wait_for_edit_limit(progress, error)
    seconds = error.retry_after || 1
    raise error unless seconds.between?(0, MAX_EDIT_COOLDOWN_SECONDS)

    progress.pause(seconds)
  end

  def edit_final_reply(message_id, progress)
    begin
      edit_reply(message_id, text)
    rescue TelegramRichClient::RateLimited => e
      wait_for_edit_limit(progress, e)
      edit_reply(message_id, text)
    end
  rescue TelegramRichClient::FormattingRejected
    rich_client.edit_literal(chat_id: chat.id, message_id: message_id, text: text)
  rescue TelegramRichClient::Ambiguous => uncertain
    # Only a confirmed identical edit resolves the first uncertain result.
    begin
      edit_reply(message_id, text)
    rescue TelegramRichClient::Error
      raise uncertain
    end
  end

  def rich_client
    @rich_client ||= TelegramRichClient.new(token: Settings.telegram['token'], persistent: true)
  end

  # Common chat_id (+ optional forum thread) params for media sends, merged
  # with the type-specific payload. Splatted as keywords at the call site.
  def media_params(extra)
    p = { chat_id: chat.id }
    p[:message_thread_id] = @message_thread_id if @message_thread_id
    p.merge(extra)
  end

  def sanitize_markdown(text)
    # Replace **bold** with *bold* (Telegram legacy Markdown uses single *)
    result = text.gsub(/\*\*(.+?)\*\*/, '*\1*')
    # Wrap markdown tables in code blocks (Telegram doesn't render tables)
    result = result.gsub(/(?:^[ \t]*\|.+\|[ \t]*\n){2,}/m) { |table| "```\n#{table.gsub(/[*_`]/, '')}```\n" }
    # Neutralize GFM-only constructs legacy Markdown can't render, so a
    # rich→classic fallback (and the rich-off kill-switch state) isn't littered
    # with literal ||…|| / ~~…~~ / # markup — and a spoiler doesn't reveal as
    # bare bars. Done outside code spans so `a || b` / `#comment` in code survive.
    result = strip_gfm_only(result)
    # Escape underscores inside words to prevent broken italic,
    # but skip code blocks (```...```) and inline code (`...`)
    result = result.gsub(/```.*?```|`[^`]+`/m) { |m| m.gsub('_', "\x00") }
    result = result.gsub(/(?<=\w)_(?=\w)/, '\\_')
    result = result.gsub("\x00", '_')
    result
  end

  # Remove GFM-only markers legacy Markdown ignores, preserving code spans
  # verbatim (split keeps the delimiters at odd indices).
  def strip_gfm_only(text)
    text.split(/(```.*?```|`[^`]+`)/m).each_with_index.map { |seg, i|
      i.odd? ? seg : seg
        .gsub(/\|\|(.+?)\|\|/m, '\1')     # ||spoiler|| → spoiler
        .gsub(/~~(.+?)~~/m, '\1')         # ~~strike~~ → strike
        .gsub(/^ {0,3}#+[ \t]+/, '')      # leading "# " heading marker → drop
    }.join
  end

  MAX_MESSAGE_LENGTH = 4096

  def send_chunk(chunk)
    params = { chat_id: chat.id, text: sanitize_markdown(chunk), parse_mode: 'Markdown' }
    params[:reply_to_message_id] = @reply_to_message_id if @reply_to_message_id
    params[:message_thread_id]   = @message_thread_id   if @message_thread_id
    params[:reply_markup] = reply_markup if reply_markup

    retried = false
    begin
      @api.sendMessage(params)
    rescue StandardError => e
      raise if retried

      if TaskDeliveryErrors.pre_send_connection_error?(e)
        logger.warn "#{self.class.name}#send_chunk: Telegram connection failed before send; retrying once"
      elsif TaskDeliveryErrors.telegram_markdown_rejection?(e)
        logger.warn "#{self.class.name}#send_chunk: Telegram rejected Markdown; retrying as plain text"
        params = params.merge(text: chunk).except(:parse_mode)
      else
        raise
      end
      retried = true
      retry
    end
  end

  def extract_message_id(resp)
    return nil unless resp
    return resp.message_id if resp.respond_to?(:message_id)
    return nil unless resp.is_a?(Hash)
    resp.dig('result', 'message_id') || resp['message_id']
  end

  def split_text(text)
    return [text] if text.length <= MAX_MESSAGE_LENGTH

    chunks = []
    lines = text.lines
    current = +''

    lines.each do |line|
      if current.length + line.length > MAX_MESSAGE_LENGTH && !current.empty?
        chunks << current
        current = +''
      end
      current << line
    end
    chunks << current unless current.empty?
    chunks
  end

  def reply_markup
    if answers
      ReplyMarkupFormatter.new(answers).get_markup
    end
  end
end
