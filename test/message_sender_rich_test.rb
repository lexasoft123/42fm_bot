require_relative 'test_helper'
require 'ostruct'
require 'telegram/bot'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)
require_relative '../lib/message_sender'

# MessageSender's rich-first / classic-fallback behaviour. The rich client is
# injected; the classic path is exercised against a fake bot.api.
class MessageSenderRichTest < Minitest::Test
  class FakeApi
    attr_reader :calls
    def initialize; @calls = []; end
    def sendChatAction(**k); @calls << [:sendChatAction, k]; end
    def sendMessage(params); @calls << [:sendMessage, params]; OpenStruct.new(message_id: 111); end
  end
  FakeBot  = Struct.new(:api)
  FakeChat = Struct.new(:id, :title)

  class FakeRich
    attr_reader :calls, :edits
    def initialize(result: nil, raise_with: nil, raise_class: TelegramRichClient::Error)
      @result = result; @raise_with = raise_with; @raise_class = raise_class; @calls = []
      @edits = []
    end
    def send_rich(**kw)
      @calls << kw
      raise @raise_class, @raise_with if @raise_with
      @result
    end

    def edit_rich(**params)
      @edits << params
      true
    end
  end

  NoPause = Struct.new(:ticks) do
    def pause = self.ticks += 1
    def reveal_draft(*) = false
  end

  def setup
    @prev = Settings.instance_variable_get(:@_settings)
    set_rich(true)
    @api  = FakeApi.new
    @bot  = FakeBot.new(@api)
    @chat = FakeChat.new(-100, 'Test')
  end

  def teardown
    Settings.instance_variable_set(:@_settings, @prev)
  end

  def set_rich(on)
    Settings.instance_variable_set(:@_settings,
      OpenStruct.new(telegram: { 'rich_messages' => on, 'token' => 'T' }))
  end

  def sender(rich:, text: 'hello', **opts)
    MessageSender.new(bot: @bot, chat: @chat, text: text, rich_client: rich, **opts)
  end

  def sent_messages; @api.calls.select { |c| c[0] == :sendMessage }; end

  def test_rich_success_returns_id_and_skips_classic
    rich = FakeRich.new(result: { 'message_id' => 777 })
    id = sender(rich: rich).send
    assert_equal 777, id
    assert_equal 1, rich.calls.size
    assert_empty sent_messages, 'classic sendMessage must NOT run on rich success'
  end

  def test_animated_reply_grows_in_the_same_message_and_keeps_topic_and_reply_target
    rich = FakeRich.new(result: { 'message_id' => 777 })
    progress = NoPause.new(0)
    message_sender = sender(rich: rich, text: 'Полный ответ.', message_thread_id: 8, reply_to_message_id: 55)

    assert_equal 777, message_sender.send_animated(progress, ['Пол', 'Полный', 'Полный от'])
    assert_equal [{ chat_id: -100, markdown: 'Пол', message_thread_id: 8, reply_to_message_id: 55 }], rich.calls
    assert_equal ['Полный', 'Полный от', 'Полный ответ.'], rich.edits.map { |edit| edit.fetch(:markdown) }
    assert_equal [777, 777, 777], rich.edits.map { |edit| edit.fetch(:message_id) }
    assert_equal 3, progress.ticks
    assert_equal 'Полный ответ.', message_sender.delivered_text
    assert_empty sent_messages
  end

  def test_shutdown_skips_intermediate_edits_and_delivers_the_final_answer
    rich = FakeRich.new(result: { 'message_id' => 777 })
    message_sender = sender(rich: rich, text: 'Полный ответ.')
    TelegramReplyProgress::DELIVERY_POOL.stub(:running?, false) do
      assert_equal 777, message_sender.send_animated(NoPause.new(0), ['Пол', 'Полный'])
    end
    assert_equal ['Полный ответ.'], rich.edits.map { |edit| edit.fetch(:markdown) }
    assert_equal 'Полный ответ.', message_sender.delivered_text
    assert_nil message_sender.delivery_error
  end

  def test_animated_reply_retries_the_final_edit_by_id_after_an_ambiguous_result
    rich = FakeRich.new(result: { 'message_id' => 777 })
    rich.define_singleton_method(:edit_rich) do |**params|
      super(**params)
      raise TelegramRichClient::Ambiguous, 'timeout' if edits.one?
      true
    end
    message_sender = sender(rich: rich, text: 'Полный ответ.')

    assert_equal 777, message_sender.send_animated(NoPause.new(0), ['Пол'])
    assert_equal [777, 777], rich.edits.map { |edit| edit.fetch(:message_id) }
    assert_equal 'Полный ответ.', message_sender.delivered_text
    assert_nil message_sender.delivery_error
    assert_empty sent_messages
  end

  def test_invalid_intermediate_formatting_does_not_skip_the_next_preview
    rich = FakeRich.new(result: { 'message_id' => 777 })
    rich.define_singleton_method(:edit_rich) do |**params|
      super(**params)
      raise TelegramRichClient::FormattingRejected if edits.one?
      true
    end

    message_sender = sender(rich: rich, text: 'Полный ответ.')
    assert_equal 777, message_sender.send_animated(NoPause.new(0), ['Пол', 'Полный', 'Полный от'])
    assert_equal [777, 777, 777], rich.edits.map { |edit| edit.fetch(:message_id) }
    assert_equal ['Полный', 'Полный от', 'Полный ответ.'], rich.edits.map { |edit| edit.fetch(:markdown) }
    assert_nil message_sender.delivery_error
  end

  def test_final_formatting_failure_recovers_on_the_original_message_without_exposing_spoilers
    requests = []
    rich = TelegramRichClient.new(token: 'T', http_post: lambda do |url, json|
      method = url.split('/').last
      payload = JSON.parse(json)
      requests << [method, payload]
      if method == 'editMessageText' && payload.fetch('rich_message').key?('markdown')
        { ok: false, error_code: 400, description: "Bad Request: can't parse entities" }.to_json
      else
        { ok: true, result: { message_id: 777 } }.to_json
      end
    end)
    reply = 'Полный ответ: ||секрет||'
    message_sender = sender(rich: rich, text: reply)
    assert_equal 777, message_sender.send_animated(NoPause.new(0), ['Пол'])
    assert_nil message_sender.delivery_error
    assert_equal reply, message_sender.delivered_text
    assert_equal %w[sendRichMessage editMessageText editMessageText], requests.map(&:first)
    fallback = requests.last.last
    assert_equal 777, fallback.fetch('message_id')
    assert_equal({ 'type' => 'spoiler', 'text' => reply }, fallback.dig('rich_message', 'blocks', 0, 'text'))
    assert_empty sent_messages
  end

  def test_confirmed_uneditable_preview_is_recorded_and_replaced_once
    rich = FakeRich.new(result: { 'message_id' => 777 })
    rich.define_singleton_method(:send_rich) do |**args|
      super(**args)
      { 'message_id' => 776 + calls.length }
    end
    rich.define_singleton_method(:edit_rich) { |**_| raise TelegramRichClient::Uneditable, 'locked' }
    msg = sender(rich: rich, text: 'Полный ответ.', message_thread_id: 8, reply_to_message_id: 55)
    assert_equal 778, msg.send_animated(NoPause.new(0), ['Пол'])
    assert_equal [777, 'Пол'], msg.preview_receipt
    assert_equal ['Пол', 'Полный ответ.'], rich.calls.map { |c| c[:markdown] }
    assert_equal [8, 55], rich.calls.last.values_at(:message_thread_id, :reply_to_message_id)
    assert_equal 'Полный ответ.', msg.delivered_text
    assert_nil msg.delivery_error
  end

  def test_uncertain_final_edit_never_creates_a_replacement
    rich = FakeRich.new(result: { 'message_id' => 777 })
    rich.define_singleton_method(:edit_rich) do |**params|
      super(**params)
      raise(edits.one? ? TelegramRichClient::Ambiguous : TelegramRichClient::Uneditable)
    end
    msg = sender(rich: rich, text: 'Полный ответ.')
    assert_equal 777, msg.send_animated(NoPause.new(0), ['Пол'])
    assert_instance_of TelegramRichClient::Ambiguous, msg.delivery_error
    assert_equal 1, rich.calls.length
  end

  def test_animated_reply_skips_remaining_previews_and_waits_for_the_final_edit
    rich = FakeRich.new(result: { 'message_id' => 777 })
    rich.define_singleton_method(:edit_rich) do |**params|
      super(**params)
      raise TelegramRichClient::RateLimited.new(2) if edits.one?
      true
    end
    pauses = []
    progress = NoPause.new(0)
    progress.define_singleton_method(:pause) { |seconds = :frame| pauses << seconds }
    message_sender = sender(rich: rich, text: 'Полный ответ.')

    assert_equal 777, message_sender.send_animated(progress, ['Пол', 'Полный', 'Полный от'])
    assert_equal [:frame, 2], pauses
    assert_equal ['Полный', 'Полный ответ.'], rich.edits.map { |edit| edit.fetch(:markdown) }
    assert_equal [777, 777], rich.edits.map { |edit| edit.fetch(:message_id) }
    assert_equal 'Полный ответ.', message_sender.delivered_text
    assert_nil message_sender.delivery_error
  end

  def test_animated_reply_retries_the_final_edit_after_a_short_rate_limit
    rich = FakeRich.new(result: { 'message_id' => 777 })
    rich.define_singleton_method(:edit_rich) do |**params|
      super(**params)
      raise TelegramRichClient::RateLimited.new(1) if edits.one?
      true
    end
    pauses = []
    progress = NoPause.new(0)
    progress.define_singleton_method(:pause) { |seconds = :frame| pauses << seconds }
    message_sender = sender(rich: rich, text: 'Полный ответ.')

    assert_equal 777, message_sender.send_animated(progress, ['Пол'])
    assert_equal [:frame, 1], pauses
    assert_equal [{ chat_id: -100, message_id: 777, markdown: 'Полный ответ.' }] * 2, rich.edits
    assert_equal 'Полный ответ.', message_sender.delivered_text
    assert_nil message_sender.delivery_error
  end

  def test_rejected_rich_falls_back_to_classic
    rich = FakeRich.new(raise_with: 'bad markdown', raise_class: TelegramRichClient::Rejected)
    id = sender(rich: rich).send
    assert_equal 111, id, 'returns the classic sendMessage id'
    assert_equal 1, rich.calls.size
    assert_equal 1, sent_messages.size, 'rejected (definitely not sent) must fall back'
  end

  # The whole point of finding #1: a maybe-delivered rich send must NOT trigger
  # a classic re-send (would duplicate the message in the chat).
  def test_ambiguous_rich_does_not_fall_back
    rich = FakeRich.new(raise_with: 'read timeout', raise_class: TelegramRichClient::Ambiguous)
    message_sender = sender(rich: rich)
    id = message_sender.send
    assert_nil id, 'no DB row when the id is unknown'
    assert_instance_of TelegramRichClient::Ambiguous, message_sender.delivery_error
    assert_empty sent_messages, 'ambiguous (maybe-sent) must NOT duplicate via classic'
  end

  def test_ok_without_message_id_suppresses_fallback
    rich = FakeRich.new(result: {}) # ok:true-equivalent Message hash, but no message_id
    id = sender(rich: rich).send
    assert_nil id
    assert_empty sent_messages, 'confirmed-sent-without-id must NOT double-send'
  end

  def test_classic_path_strips_gfm_only_markers
    set_rich(false)
    rich = FakeRich.new(result: { 'message_id' => 1 })
    MessageSender.new(bot: @bot, chat: @chat, rich_client: rich,
                      text: "# Заголовок\n||секрет|| и ~~старое~~").send
    sent = sent_messages.first[1][:text]
    refute_includes sent, '||'
    refute_includes sent, '~~'
    refute_includes sent, '#'
    assert_includes sent, 'секрет'
    assert_includes sent, 'старое'
    assert_includes sent, 'Заголовок'
  end

  def test_classic_path_preserves_code_span_pipes
    set_rich(false)
    rich = FakeRich.new(result: { 'message_id' => 1 })
    MessageSender.new(bot: @bot, chat: @chat, rich_client: rich, text: 'logic: `a || b`').send
    assert_includes sent_messages.first[1][:text], '`a || b`', 'pipes inside code must survive'
  end

  def test_flag_off_skips_rich_entirely
    set_rich(false)
    rich = FakeRich.new(result: { 'message_id' => 1 })
    id = sender(rich: rich).send
    assert_empty rich.calls, 'rich must not be attempted when flag off'
    assert_equal 1, sent_messages.size
    assert_equal 111, id
  end

  def test_classic_retries_the_production_tls_handshake_failure_only_once
    set_rich(false)
    calls = []
    @api.define_singleton_method(:sendMessage) do |params|
      calls << params
      raise Faraday::SSLError, 'SSL_connect returned=1 state=error: unexpected eof' if calls.one?
      OpenStruct.new(message_id: 45)
    end
    @api.define_singleton_method(:sendChatAction) { |**| flunk 'sending text does not need a typing request' }

    assert_equal 45, sender(rich: nil, message_thread_id: 8).send
    assert_equal 2, calls.length
    assert_equal calls.first, calls.last
    assert_equal 8, calls.last[:message_thread_id]
  end

  def test_classic_does_not_repeat_an_ambiguous_send_as_plain_text
    set_rich(false)
    calls = []
    @api.define_singleton_method(:sendMessage) do |params|
      calls << params
      raise Faraday::TimeoutError, 'response timed out'
    end

    assert_raises(Faraday::TimeoutError) { sender(rich: nil).send }
    assert_equal 1, calls.length
  end

  def test_reply_keyboard_forces_classic
    rich = FakeRich.new(result: { 'message_id' => 5 })
    MessageSender.new(bot: @bot, chat: @chat, text: 'q',
                      answers: [{ text: 'a' }, { text: 'b' }], rich_client: rich).send
    assert_empty rich.calls, 'messages carrying a reply keyboard must use classic'
    assert_equal 1, sent_messages.size
  end

  def test_rich_forwards_thread_and_reply_and_raw_text
    rich = FakeRich.new(result: { 'message_id' => 9 })
    MessageSender.new(bot: @bot, chat: @chat, text: '**x**', rich_client: rich,
                      message_thread_id: 3, reply_to_message_id: 8).send
    kw = rich.calls.first
    assert_equal 3, kw[:message_thread_id]
    assert_equal 8, kw[:reply_to_message_id]
    assert_equal '**x**', kw[:markdown], 'text is sent raw (no sanitize_markdown)'
  end

  def test_missing_telegram_settings_is_safe_classic
    Settings.instance_variable_set(:@_settings, OpenStruct.new) # no telegram key
    rich = FakeRich.new(result: { 'message_id' => 1 })
    id = sender(rich: rich).send
    assert_empty rich.calls
    assert_equal 111, id
  end
end
