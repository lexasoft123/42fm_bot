require_relative 'test_helper'
require 'json'
require 'ostruct'
require 'telegram/bot'
require_relative '../lib/telegram_rich_client'
require_relative '../lib/telegram_reply_progress'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

# Unit tests for the Rich Messages HTTP client. The HTTP layer is injected
# (`http_post`) so nothing hits the network.
class TelegramRichClientTest < Minitest::Test
  def ok_body(message_id: 555)
    { ok: true, result: { message_id: message_id, text: 'x' } }.to_json
  end

  def test_builds_request_and_returns_result
    cap = {}
    c = TelegramRichClient.new(token: 'TOK',
      http_post: ->(url, json) { cap[:url] = url; cap[:json] = json; ok_body(message_id: 42) })
    result = c.send_rich(chat_id: -100, markdown: '**hi**', message_thread_id: 7, reply_to_message_id: 9)

    assert_equal 42, result['message_id']
    assert_equal 'https://api.telegram.org/botTOK/sendRichMessage', cap[:url]
    body = JSON.parse(cap[:json])
    assert_equal(-100, body['chat_id'])
    assert_equal '**hi**', body.dig('rich_message', 'markdown')
    assert_equal 7, body['message_thread_id']
    assert_equal 9, body.dig('reply_parameters', 'message_id')
    refute body['rich_message'].key?('skip_entity_detection')
  end

  def test_persistent_session_reuses_one_connection_until_closed
    requests = []
    connection = OpenStruct.new
    connection.define_singleton_method(:started?) { !!self.active }
    connection.define_singleton_method(:start) { self.active = true; self }
    connection.define_singleton_method(:finish) { self.active = false }
    connection.define_singleton_method(:request) do |req|
      requests << req.path.split('/').last
      OpenStruct.new(body: '{"ok":true,"result":{"message_id":88}}')
    end
    constructions = 0
    build = ->(*) { constructions += 1; connection }
    rich = TelegramRichClient.new(token: 'T', persistent: true)

    Net::HTTP.stub(:new, build) do
      rich.send_preview(chat_id: 1, text: 'Привет')
      rich.edit_preview(chat_id: 1, message_id: 88, text: 'Привет!')
      rich.edit_rich(chat_id: 1, message_id: 88, markdown: '**Привет!**')
      assert connection.started?
      rich.close
    end

    assert_equal 1, constructions
    assert_equal %w[sendRichMessage editMessageText editMessageText], requests
    refute connection.started?
  end

  def test_edits_rich_text_by_message_id
    requests = []
    client = TelegramRichClient.new(token: 'T', http_post: ->(url, body) {
      requests << [url.split('/').last, JSON.parse(body)]
      ok_body(message_id: 42)
    })

    assert_equal 42, client.edit_rich(chat_id: 1, message_id: 42, markdown: '**Ответ**')['message_id']
    assert_equal [['editMessageText', { 'chat_id' => 1, 'message_id' => 42, 'rich_message' => { 'markdown' => '**Ответ**' } }]], requests
  end

  def test_already_applied_edit_counts_as_success
    client = TelegramRichClient.new(token: 'T', http_post: ->(*) {
      { ok: false, error_code: 400, description: 'Bad Request: message is not modified' }.to_json
    })

    assert_equal true, client.edit_rich(chat_id: 1, message_id: 42, markdown: 'Ответ')
  end

  def test_edit_rate_limit_preserves_telegram_cooldown
    client = TelegramRichClient.new(token: 'T', http_post: ->(*) {
      { ok: false, error_code: 429, description: 'Too Many Requests', parameters: { retry_after: 2 } }.to_json
    })

    error = assert_raises(TelegramRichClient::RateLimited) { client.edit_rich(chat_id: 1, message_id: 42, markdown: 'Ответ') }
    assert_equal 2, error.retry_after
  end

  def test_omits_optional_fields
    cap = {}
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, j) { cap[:json] = j; ok_body })
    c.send_rich(chat_id: 1, markdown: 'hi')
    body = JSON.parse(cap[:json])
    refute body.key?('message_thread_id')
    refute body.key?('reply_parameters')
  end

  def test_skip_entity_detection_flag
    cap = {}
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, j) { cap[:json] = j; ok_body })
    c.send_rich(chat_id: 1, markdown: 'hi', skip_entity_detection: true)
    assert_equal true, JSON.parse(cap[:json]).dig('rich_message', 'skip_entity_detection')
  end

  # ok:false ⇒ Telegram validated and did NOT create the message ⇒ Rejected (safe fallback).
  def test_not_ok_is_rejected
    c = TelegramRichClient.new(token: 'T',
      http_post: ->(_u, _j) { { ok: false, description: 'Bad Request: nope' }.to_json })
    e = assert_raises(TelegramRichClient::Rejected) { c.send_rich(chat_id: 1, markdown: 'x') }
    assert_includes e.message, 'nope'
  end

  def test_overlength_is_rejected_before_http
    called = false
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, _j) { called = true; ok_body })
    e = assert_raises(TelegramRichClient::Rejected) { c.send_rich(chat_id: 1, markdown: 'a' * 32_769) }
    assert_includes e.message, 'too long'
    refute called, 'over-length must be rejected before any HTTP call'
  end

  # Length is counted in CHARACTERS: 20k Cyrillic chars = 40k bytes, still under
  # the 32768-CHAR rich limit, so the rich path must be attempted (finding #2).
  def test_overlength_counts_chars_not_bytes
    called = false
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, _j) { called = true; ok_body })
    c.send_rich(chat_id: 1, markdown: 'я' * 20_000)
    assert called, '20k Cyrillic chars (40k bytes) is under the 32768-char limit'
  end

  # A read timeout means the request WENT OUT — Telegram may have posted it —
  # so it's Ambiguous (the caller must NOT fall back / duplicate). An open
  # timeout means it never connected ⇒ Rejected (safe fallback). (finding #1)
  def test_read_timeout_is_ambiguous
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, _j) { raise Net::ReadTimeout })
    assert_raises(TelegramRichClient::Ambiguous) { c.send_rich(chat_id: 1, markdown: 'x') }
  end

  def test_open_timeout_is_rejected
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, _j) { raise Net::OpenTimeout })
    assert_raises(TelegramRichClient::Rejected) { c.send_rich(chat_id: 1, markdown: 'x') }
  end

  def test_unknown_transport_error_is_ambiguous
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, _j) { raise 'boom' })
    e = assert_raises(TelegramRichClient::Ambiguous) { c.send_rich(chat_id: 1, markdown: 'x') }
    assert_includes e.message, 'boom'
  end

  def test_invalid_json_response_keeps_delivery_unconfirmed
    c = TelegramRichClient.new(token: 'T', http_post: ->(_u, _j) { '<html>502</html>' })
    assert_raises(TelegramRichClient::Ambiguous) { c.send_rich(chat_id: 1, markdown: 'x') }
  end

  def test_missing_token_raises
    assert_raises(TelegramRichClient::Error) { TelegramRichClient.new(token: '') }
  end
end

class TelegramReplyProgressTest < Minitest::Test
  def setup
    @requests = []
    @now = 0
    @api = Telegram::Bot::Api.new('local-test')
    @transport = Object.new
    requests = @requests
    @transport.define_singleton_method(:post) do |path, params|
      requests << [path.split('/').last, params]
      Struct.new(:status, :body).new(200, '{"ok":true,"result":true}')
    end
  end

  def test_heartbeat_refreshes_typing_without_model_output_and_stops_when_done
    progress = build_progress
    tick = nil
    stopped = false
    heartbeat = Object.new
    heartbeat.define_singleton_method(:execute) { nil }
    heartbeat.define_singleton_method(:shutdown) { stopped = true }
    timer = lambda do |**_options, &block|
      tick = block
      heartbeat
    end

    @api.stub(:connection, @transport) do
      Concurrent::TimerTask.stub(:new, timer) do
        progress.track do
          @now += 1
          tick.call
          assert_equal 1, @requests.size
          @now += 3
          tick.call
          assert_equal 2, @requests.size
        end
      end
      @now += 4
      tick.call
    end

    assert stopped
    assert_equal [['sendChatAction', { chat_id: 1, message_thread_id: 8, action: 'typing' }]] * 2, @requests
  end

  def test_model_progress_signals_share_the_typing_rate_limit
    progress = build_progress
    @api.stub(:connection, @transport) do
      progress.call(:thinking)
      progress.call(:answer)
      @now += 4
      progress.call(:tool)
    end

    assert_equal [['sendChatAction', { chat_id: 1, message_thread_id: 8, action: 'typing' }]] * 2, @requests
  end

  def test_live_private_preview_extends_the_thinking_draft_and_keeps_protected_content_hidden
    progress = build_progress(private_chat: true)
    @api.stub(:connection, @transport) do
      progress.track do
        progress.preview_answer('Это первые')
        progress.call
        assert_equal ['Думаю…', 'Это первые'], draft_blocks.map { |block| block.fetch('text') }
        progress.preview_answer('Это первые слова ||секрет||')
        @now += 0.5
        progress.call
        assert_equal 2, @requests.size
        @now += 0.5
        progress.call
        assert_equal ['Думаю…', 'Это первые', 'Это первые слова'], draft_blocks.map { |block| block.fetch('text') }
      end
      progress.stub(:pause, ->(seconds) { @now += seconds }) do
        TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(&work) { work.call; true }) do
          assert progress.enqueue('Это первые слова проверенного ответа с пояснением. ||секрет||') { |frames|
            progress.finish_live_draft(frames)
          }
        end
      end
    end

    assert_equal ['sendRichMessageDraft'] * 5, @requests.map(&:first)
    assert_equal %w[thinking paragraph paragraph paragraph paragraph], draft_blocks.map { |block| block.fetch('type') }
    assert_equal [57] * 5, @requests.map { |_, payload| payload[:draft_id] }
    assert_equal 'Это первые слова проверенного ответа с пояснением.', draft_blocks.last.fetch('text')
    refute draft_blocks.any? { |block| block.fetch('text').include?('секрет') }
    TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(&work) { work.call; true }) do
      assert progress.enqueue('Это уже проверенный ответ.') { |frames| assert_empty frames }
    end
  end

  def test_group_final_keeps_its_edit_slot_when_the_remaining_text_needs_no_preview
    progress = build_progress
    live = progress.live_reply
    events = []
    live.stub(:published?, true) do
      live.stub(:message_id, 88) do
        live.stub(:last_text, 'abcdefgh') do
          live.stub(:update_delay, 0.87) do
            progress.stub(:pause, ->(seconds) { events << seconds }) do
              TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(&work) { work.call; true }) do
                assert progress.enqueue('abcdefghijklmnopqrstuvwxyz12') { |frames|
                  assert_empty frames
                  events << :final
                }
              end
            end
          end
        end
      end
    end
    assert_equal [0.87, :final], events
  end

  def test_typing_timeout_allows_the_next_heartbeat
    progress = build_progress
    @api.stub(:connection, -> { raise Timeout::Error }) { progress.call(:thinking) }
    @now += 4
    @api.stub(:connection, @transport) do
      progress.call(:answer)
    end

    assert_equal ['sendChatAction'], @requests.map(&:first)
  end

  def test_term_waits_for_an_accepted_reply_delivery
    child = <<~'RUBY'
      require './lib/telegram_reply_progress'
      require 'logger'
      LOGGER = Logger.new(IO::NULL)
      TelegramReplyProgress.install_shutdown_hook
      progress = TelegramReplyProgress.new(api: nil, chat_id: 1, message_id: 57, thread_id: nil, private_chat: true)
      STDOUT.sync = true
      TelegramReplyControls::POOL.post do
        puts 'accepted'
        sleep 0.01 while TelegramReplyControls::POOL.running?
        abort 'delivery closed before generation' unless progress.enqueue('Достаточно длинный ответ.') {
          sleep 0.01 while TelegramReplyProgress::DELIVERY_POOL.running?
          puts 'completed'
        }
      end
      sleep
    RUBY
    io = IO.popen([RbConfig.ruby, '-e', child])
    Timeout.timeout(10) do
      assert_equal "accepted\n", io.gets
      Process.kill('TERM', io.pid)
      assert_equal "completed\n", io.gets
      io.close
      assert_predicate $?, :success?
    end
  ensure
    if io && !io.closed?
      begin
        Process.kill('KILL', io.pid)
      rescue Errno::ESRCH
        # The child exited while the test was handling the failure.
      end
      io.close
    end
  end

  def test_term_waits_for_final_delivery_on_an_interactive_worker
    child = <<~'RUBY'
      require './lib/telegram_reply_progress'
      require 'logger'
      require 'ostruct'
      LOGGER = Logger.new(IO::NULL)
      TelegramReplyProgress.install_shutdown_hook
      source = OpenStruct.new(message_id: 57, chat: OpenStruct.new(id: 1, type: 'private'))
      STDOUT.sync = true
      TelegramReplyControls.start(source) do |turn|
        turn.complete!
        puts 'generation complete'
        sleep 0.01 while TelegramReplyProgress::DELIVERY_POOL.running?
        sleep 0.1
        puts 'final delivered'
      end
      sleep
    RUBY
    io = IO.popen([RbConfig.ruby, '-e', child])
    Timeout.timeout(10) do
      assert_equal "generation complete\n", io.gets
      Process.kill('TERM', io.pid)
      assert_equal "final delivered\n", io.gets
      io.close
      assert_predicate $?, :success?
    end
  ensure
    if io && !io.closed?
      begin
        Process.kill('KILL', io.pid)
      rescue Errno::ESRCH
        # Test child already exited.
      end
      io.close
    end
  end

  def test_reveal_frames_grow_and_keep_spoilers_hidden
    progress = build_progress(private_chat: true)
    pool = TelegramReplyProgress::DELIVERY_POOL
    run_inline = ->(&work) { work.call; true }
    reply = 'Видимый текст перед спойлером ||секрет||'
    pool.stub(:post, run_inline) do
      assert progress.enqueue(reply) { |frames|
        assert_operator frames.size, :>, 1
        assert frames.each_cons(2).all? { |a, b| b.start_with?(a) && b.length > a.length }
        assert frames.all? { |frame| reply.start_with?(frame) && !frame.include?('секрет') }
        assert TelegramReplyProgress.delivering?(1, 57)
      }
    end
    refute TelegramReplyProgress.delivering?(1, 57)
  end

  def test_long_private_reply_starts_small_and_grows_within_the_draft_budget
    progress = build_progress(private_chat: true)
    reply = '👩‍🎤' + ('а' * 159)
    pool = TelegramReplyProgress::DELIVERY_POOL
    pool.stub(:post, ->(&work) { work.call; true }) do
      assert progress.enqueue(reply) { |frames|
        assert_equal '👩‍🎤аааа', frames.first
        assert_equal 9, frames.size
        lengths = (frames + [reply]).map { |frame| frame.grapheme_clusters.length }
        assert lengths.each_cons(2).all? { |a, b| (b - a).between?(1, 18) }
      }
    end
  end

  def test_private_thinking_draft_refreshes_then_animates_text_with_the_same_id_and_topic
    progress = build_progress(private_chat: true)
    reply = '**Добрый вечер.** Как дела?'
    pauses = []
    @api.stub(:connection, @transport) do
      progress.track do
        assert_equal ['sendRichMessageDraft'], @requests.map(&:first)
        @now += 19
        progress.call(:thinking)
        assert_equal 1, @requests.size
        @now += 1
        progress.call(:thinking)
        assert_equal 2, @requests.size
      end
      @now += 20
      progress.call(:thinking)
      progress.stub(:pause, ->(seconds) { pauses << seconds }) do
        assert progress.reveal_draft(reply, ['**Доб', '**Добрый вечер.**'])
      end
    end

    assert_equal ['sendRichMessageDraft'] * 5, @requests.map(&:first)
    assert_equal [57] * 5, @requests.map { |_method, params| params.fetch(:draft_id) }
    assert_equal [8] * 5, @requests.map { |_method, params| params.fetch(:message_thread_id) }
    assert_equal ['Думаю…', 'Думаю…', '**Доб', '**Добрый вечер.**', reply], draft_blocks.map { |block| block.fetch('text') }
    assert_equal [0.4, 0.4, 0.8], pauses
    refute @requests.any? { |_method, params| params.key?(:parse_mode) }
  end

  def test_failed_thinking_draft_falls_back_to_typing_and_retries_on_the_next_heartbeat
    progress = build_progress(private_chat: true)
    @api.stub(:connection, @transport) do
      @api.stub(:send_rich_message_draft, false) do
        @api.stub(:send_message_draft, ->(**) { raise Timeout::Error }) { progress.call(:thinking) }
      end
      @now += 4
      progress.call(:thinking)
    end

    assert_equal [
      ['sendChatAction', { chat_id: 1, message_thread_id: 8, action: 'typing' }],
      ['sendRichMessageDraft', { chat_id: 1, message_thread_id: 8, draft_id: 57,
                                 rich_message: '{"blocks":[{"type":"thinking","text":"Думаю…"}],"skip_entity_detection":true}' }]
    ], @requests
  end

  def test_private_tool_activity_shows_running_and_recent_steps_on_the_answer_draft
    progress = build_progress(private_chat: true)
    @api.stub(:connection, @transport) do
      progress.track do
        progress.tool_started('google_search')
        @now = 0.5
        progress.call
        assert_equal 1, @requests.size
        @now = 1
        progress.call
        assert_equal 2, @requests.size
        progress.tool_finished('google_search', outcome: :finished)
        progress.tool_started('google_search')
        progress.tool_finished('google_search', outcome: :finished)
        progress.tool_started('generate_image')
        @now = 2
        progress.call
        progress.tool_finished('generate_image', outcome: :queued)
        @now = 3
        progress.call
      end
      progress.stub(:pause, nil) do
        assert progress.reveal_draft('Готовый ответ', ['Готов'])
      end
    end

    assert_equal ['sendRichMessageDraft'] * 6, @requests.map(&:first)
    assert @requests.all? { |_, payload| payload.values_at(:chat_id, :message_thread_id, :draft_id) == [1, 8, 57] }
    assert_equal %w[thinking thinking thinking thinking paragraph paragraph], draft_blocks.map { |block| block.fetch('type') }
    assert_equal ['Думаю…', '🔎 Ищу в интернете…', '🖼 Готовлю запрос на изображение…', '✍ Готовлю ответ…',
                  'Готов', 'Готовый ответ'], draft_blocks.map { |block| block.fetch('text') }
    image_activity = JSON.parse(@requests[2].last.fetch(:rich_message)).fetch('blocks')
    assert_equal({ 'type' => 'footer', 'text' => '• Поиск в интернете ×2' }, image_activity[1])
    summary = JSON.parse(@requests[3].last.fetch(:rich_message)).dig('blocks', 1, 'text')
    assert_equal "• Поиск в интернете ×2\n⏳ Создание изображения · в очереди", summary
    assert_equal 1, JSON.parse(@requests.last.last.fetch(:rich_message)).fetch('blocks').length
  end

  def test_failed_rich_status_keeps_thinking_and_answer_on_the_same_plain_draft
    progress = build_progress(private_chat: true)
    @api.stub(:connection, @transport) do
      @api.stub(:send_rich_message_draft, ->(**) { false }) { progress.call(:thinking) }
      @now = 1
      progress.tool_started('fetch_page')
      progress.call
      progress.stub(:pause, nil) { assert progress.reveal_draft('Готовый ответ', ['Готов']) }
    end

    assert_equal ['sendMessageDraft'] * 4, @requests.map(&:first)
    assert_equal [[57, 8, ''], [57, 8, '🌐 Читаю страницу…'], [57, 8, 'Готов'], [57, 8, 'Готовый ответ']],
                 @requests.map { |_, payload| payload.values_at(:draft_id, :message_thread_id, :text) }
  end

  def test_protected_text_is_reserved_for_the_formatted_final_reply
    progress = build_progress(private_chat: true)
    @api.stub(:connection, @transport) do
      progress.stub(:pause, nil) do
        assert progress.reveal_draft('Вот подсказка. ||Секрет||', ['Вот п', 'Вот подсказка.'])
      end
    end

    assert_equal ['Вот п', 'Вот подсказка.'], draft_blocks.map { |block| block.fetch('text') }
  end

  def test_rejected_first_private_draft_allows_a_message_preview_fallback
    progress = build_progress(private_chat: true)
    @api.stub(:connection, -> { raise Timeout::Error }) do
      refute progress.reveal_draft('Готовый ответ', ['Готов'])
    end
  end

  def test_group_progress_uses_no_drafts
    refute build_progress.reveal_draft('Ответ для группы', ['Ответ'])
    assert_empty @requests
  end

  private

  def draft_blocks
    @requests.filter_map do |method, payload|
      JSON.parse(payload.fetch(:rich_message)).fetch('blocks').first if method == 'sendRichMessageDraft'
    end
  end

  def build_progress(private_chat: false)
    TelegramReplyProgress.new(api: @api, chat_id: 1, message_id: 57, thread_id: 8,
                              private_chat: private_chat, clock: -> { @now })
  end
end
