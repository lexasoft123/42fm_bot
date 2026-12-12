require 'timeout'
require_relative 'telegram_rich_client'

# Drafts are ephemeral. The regular responder sends and stores the final reply.
class TelegramReplyProgress
  STATUS = {
    thinking: 'Думаю…',
    tool: 'Выполняю запрос…',
    answer: 'Готовлю ответ…'
  }.freeze
  TELEGRAM_TIMEOUT = 1
  TYPING_INTERVAL = 4
  DRAFT_REFRESH_INTERVAL = 20
  DRAFT_UPDATE_INTERVAL = 1

  def self.for(api:, message:, forum_chat:)
    return unless api && Settings.respond_to?(:telegram)

    settings = Settings.telegram
    return unless settings && settings['reply_streaming'] == true
    return unless %w[private group supergroup].include?(message.chat.type)

    private_chat = message.chat.type == 'private'
    thread_id = message.message_thread_id if private_chat || forum_chat
    new(api: api, chat_id: message.chat.id, draft_id: message.message_id,
        thread_id: thread_id, rich: private_chat && settings['rich_messages'])
  end

  def initialize(api:, chat_id:, draft_id:, thread_id:, rich:, clock: nil)
    @api = api
    @target = { chat_id: chat_id }
    @target[:message_thread_id] = thread_id if thread_id
    @draft_id = draft_id
    @rich = rich && draft_id.is_a?(Integer) && draft_id.positive?
    @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
  end

  def call(phase)
    return if @disabled
    label = STATUS[phase]
    return unless label

    now = @clock.call
    if @last_update
      interval = if !@rich
        TYPING_INTERVAL
      elsif phase == @last_phase
        DRAFT_REFRESH_INTERVAL
      else
        DRAFT_UPDATE_INTERVAL
      end
      return if now - @last_update < interval
    end

    @last_update = now
    @last_phase = phase
    if @rich
      @draft_visible = deliver { send_draft("<tg-thinking>#{label}</tg-thinking>") }
      @rich = false unless @draft_visible
    else
      @disabled = !deliver { @api.send_chat_action(**@target, action: 'typing') }
    end
  end

  def preview(reply)
    return unless @draft_visible && reply.is_a?(String)
    return if reply.strip.empty? || reply.length > TelegramRichClient::MAX_CHARS

    deliver { send_draft(reply) }
  end

  private

  def send_draft(markdown)
    @api.send_rich_message_draft(**@target, draft_id: @draft_id, rich_message: { markdown: markdown })
  end

  def deliver(&request)
    Timeout.timeout(TELEGRAM_TIMEOUT, &request) == true
  rescue StandardError => e
    LOGGER.debug "[chat=#{@target[:chat_id]}] Telegram reply preview failed: #{e.class}"
    false
  end
end
