require_relative 'test_helper'

# Stub Settings before loading gpt_master
module Settings
  @chat_gpt = {
    'providers' => {
      'anthropic' => { 'api_key' => 'k', 'api_type' => 'anthropic' },
      'openai'    => { 'api_key' => 'k', 'api_type' => 'openai' },
      'deepseek'  => { 'api_key' => 'k', 'api_type' => 'openai', 'api_url' => 'https://example.test/chat/completions' },
    },
    'settings' => {
      'main'    => { 'provider' => 'anthropic', 'model' => 'claude-sonnet-4-6', 'max_tokens' => 100 },
      'agent'   => { 'provider' => 'anthropic', 'model' => 'claude-sonnet-4-6', 'max_tokens' => 100 },
      'legacy_thinking' => { 'provider' => 'anthropic', 'model' => 'claude-sonnet-4-6', 'max_tokens' => 100, 'thinking_budget' => 1600 },
      'adaptive_thinking' => { 'provider' => 'anthropic', 'model' => 'claude-opus-4-7', 'max_tokens' => 100, 'thinking' => { 'type' => 'adaptive' }, 'output_config' => { 'effort' => 'high' } },
      'openai'  => { 'provider' => 'openai',    'model' => 'gpt-4' },
      'openai_reasoning' => { 'provider' => 'openai', 'model' => 'gpt-6.2-sol', 'max_tokens' => 768,
                             'completion_options' => { 'openai' => { 'max_completion_tokens' => 2048, 'reasoning_effort' => 'low' } } },
      'deepseek_override' => { 'provider' => 'deepseek', 'model' => 'deepseek-flash', 'max_tokens' => 768,
                               'completion_options' => { 'openai' => { 'max_completion_tokens' => 2048, 'reasoning_effort' => 'low' } } },
      'deepseek_thinking' => { 'provider' => 'openai', 'model' => 'deepseek-v4-pro', 'thinking' => { 'type' => 'enabled' } },
      'deepseek_capped' => { 'provider' => 'openai', 'model' => 'deepseek-v4-pro', 'max_tokens' => 32000 },
    },
    'pricing' => {
      'claude-sonnet-4-6' => { 'input' => 3, 'output' => 15, 'cache_read' => 0.30, 'cache_write' => 3.75 },
      'gpt-4'             => { 'input' => 10, 'output' => 30, 'cache_read' => 5, 'cache_write' => 0 },
    }
  }
  def self.chat_gpt; @chat_gpt; end
end unless Settings.respond_to?(:chat_gpt)

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)
unless defined?(GPT_LOGGER)
  GPT_LOGGER = Object.new
  def GPT_LOGGER.info(message); (@messages ||= []) << message; end
  def GPT_LOGGER.messages; @messages ||= []; end
end

require 'httparty'
require_relative '../models/api_usage'
require_relative '../lib/gpt_master'
require_relative '../lib/telegram_reply_progress'

# Mock HTTParty responses
class FakeResponse
  def initialize(code, body)
    @code = code
    @body = body
    @parsed = body
  end
  def code; @code; end
  def body; @body.to_json; end
  def parsed_response; @body; end
  def [](key); @body[key]; end
  def dig(*keys); @body.dig(*keys); end
end

module HTTPartyStub
  def self.with_post(post)
    HTTParty.define_singleton_method(:post, post)
    yield
  ensure
    HTTParty.singleton_class.remove_method(:post)
  end

  def self.with_response(response)
    HTTParty.define_singleton_method(:post) { |*_| response }
    yield
  ensure
    HTTParty.singleton_class.remove_method(:post) rescue nil
  end

  def self.with_responses(responses)
    queue = responses.dup
    HTTParty.define_singleton_method(:post) { |*_| queue.shift }
    yield
  ensure
    HTTParty.singleton_class.remove_method(:post) rescue nil
  end
end

class GptMasterStreamTest < BotTest
  def deadline(seconds = 0.06, &on_retry)
    config = Settings.chat_gpt.merge('first_answer_timeout_seconds' => seconds)
    Settings.stub(:chat_gpt, config) { GptFirstAnswer.new(&(on_retry || -> { true })) }
  end

  def fragment(event)
    http = Net::HTTPOK.new('1.1', '200', 'OK')
    http['Content-Type'] = 'text/event-stream'
    data = event.is_a?(String) ? event : event.to_json
    HTTParty::ResponseFragment.new("data: #{data}\n\n", http, nil)
  end

  def test_reasoning_timeout_retries_the_same_request_once_and_logs_counts_only
    requests = []
    logs = []
    packet = method(:fragment)
    post = lambda do |_url, body:, **, &consume|
      requests << JSON.parse(body)
      if requests.one?
        consume.call(packet.call(choices: [{ index: 0, delta: { reasoning_content: 'private', content: '  ' } }]))
        Queue.new.pop(timeout: 1)
        flunk 'deadline did not interrupt stalled IO'
      end
      consume.call(packet.call(choices: [{ index: 0, delta: { content: 'answer' }, finish_reason: 'stop' }]))
      consume.call(packet.call('[DONE]'))
      FakeResponse.new(200, {})
    end
    gpt = GptMaster.new([{ role: 'user', content: 'question' }], setting: 'deepseek_thinking', first_answer: deadline)
    LOGGER.stub(:info, ->(msg) { logs << msg if msg.include?(' STREAM ') }) do
      HTTPartyStub.with_post(post) do
        reply = gpt.call_raw(tools: [{ type: 'function', function: { name: 'generate_image' } }], progress: ->(*) {})
        assert_equal 'answer', reply.dig('choices', 0, 'message', 'content')
      end
    end
    assert_equal 2, requests.length
    assert_equal 'enabled', requests.first.dig('thinking','type')
    assert_equal requests.first.merge('thinking' => { 'type' => 'disabled' }), requests.last
    refute_includes logs.join, 'private'
    refute_includes logs.join, 'question'
    first, second = logs.map { |line| JSON.parse(line.partition(' STREAM ').last) }
    assert_equal ['first_answer_timeout', 7, 1], first.values_at('outcome', 'reasoning_chars', 'fragments')
    assert_nil first['first_output_ms']
    assert_equal [true, 'answer'], second.values_at('retry', 'output')
    assert_operator second['first_output_ms'], :>=, 0
  end

  def test_silent_provider_retry_expires_once_across_the_whole_turn_including_buffered_calls
    requests = []
    budget = deadline
    post = lambda do |_url, body:, **|
      requests << JSON.parse(body)
      Queue.new.pop(timeout: 1)
      flunk 'silent request was not bounded'
    end
    HTTPartyStub.with_post(post) do
      2.times { assert_nil GptMaster.new([], setting: 'adaptive_thinking', first_answer: budget).call_raw }
    end
    assert_equal %w[adaptive disabled adaptive], requests.map { |req| req.dig('thinking', 'type') }
    refute requests[1].key?('output_config')
  end

  def test_first_text_tool_and_refusal_disarm_the_timer_before_slow_preview
    tool = { index: 0, id: 'tool', function: { name: 'generate_image', arguments: '{}' } }
    [{ content: 'ok' }, { tool_calls: [tool] }, { refusal: 'declined' }].each do |delta|
      gpt = GptMaster.new([], setting: 'openai', first_answer: deadline)
      events = [{ choices: [{ index: 0, delta: delta, finish_reason: delta[:tool_calls] ? 'tool_calls' : 'stop' }] }, '[DONE]']
      streamed_post(events) do |_request, requests|
        call = -> { gpt.call_raw(progress: ->(*) {}) { |text| Queue.new.pop(timeout: 0.09) if text == 'ok' } }
        delta[:refusal] ? assert_raises(GptMaster::RefusalError, &call) : refute_nil(call.call)
        assert_equal 1, requests.length
      end
    end
  end

  def test_timeout_checks_stop_before_retry_and_cannot_be_swallowed_by_progress
    progress = Object.new
    stopped = false
    progress.define_singleton_method(:checkpoint!) { throw :stop, :stopped if stopped }
    progress.define_singleton_method(:call) do |_phase|
      stopped = true
      begin
        Queue.new.pop(timeout: 1)
      rescue StandardError
        flunk 'callback swallowed deadline'
      end
    end
    gpt = GptMaster.new([], setting: 'openai', first_answer: deadline { flunk 'retried after cancellation' })
    assert_equal :stopped, catch(:stop) { gpt.call_raw(progress: progress) }
  end

  def test_retry_cannot_chain_a_provider_recovery_or_repeat_after_action
    error = fragment(error: { code: 'server_error' })
    [false, true].each do |acted|
      budget = deadline
      budget.action! if acted
      attempts = 0
      post = lambda do |*, **, &consume|
        attempts += 1
        Queue.new.pop(timeout: 1) if attempts == 1
        consume.call(error)
      end
      HTTPartyStub.with_post(post) do
        assert_nil GptMaster.new([], setting: 'openai', first_answer: budget).call_raw(progress: ->(*) {})
      end
      assert_equal acted ? 1 : 2, attempts
    end
  end

  def test_stale_timer_cannot_interrupt_a_later_attempt
    callbacks = []
    timer = Object.new
    def timer.cancel = false
    schedule = ->(_seconds, &callback) { callbacks << callback; timer }
    Concurrent::ScheduledTask.stub(:execute, schedule) do
      guard = deadline(3)
      guard.measure('test', retrying: false) { :done }
      guard.measure('test', retrying: false) { Thread.new(&callbacks.first).value }
    end
  end

  def test_stop_exits_the_provider_stream_before_the_next_preview_or_completion
    turn = TelegramReplyControls::Turn.new(nil)
    progress = TelegramReplyProgress.new(api: nil, chat_id: 33, message_id: 57, thread_id: nil, turn: turn)
    previews = []
    finished_stream = false
    post = lambda do |_url, **, &consume|
      http = Net::HTTPOK.new('1.1', '200', 'OK')
      http['Content-Type'] = 'text/event-stream'
      chunk = ->(text) {
        event = { choices: [{ index: 0, delta: { content: text } }] }
        HTTParty::ResponseFragment.new("data: #{JSON.generate(event)}\n\n", http, nil)
      }
      consume.call(chunk.call('Первая часть'))
      turn.stop!
      consume.call(chunk.call(' скрытая после остановки'))
      finished_stream = true
    end
    HTTPartyStub.with_post(post) do
      catch(:telegram_answer_stopped) do
        master('openai').call_raw(progress: progress, &previews.method(:<<))
        flunk 'generation continued after Stop'
      end
    end

    assert_equal [nil, 'Первая часть'], previews
    refute finished_stream
  end

  def test_private_thinking_and_answer_reach_one_rich_draft_before_provider_completion
    drafts = Queue.new
    api = Object.new
    api.define_singleton_method(:send_rich_message_draft) do |**payload|
      drafts << payload
      true
    end
    now = 0.0
    in_flight_drafts = []
    turn = TelegramReplyControls::Turn.new(nil)
    progress = TelegramReplyProgress.new(api: api, chat_id: 33, message_id: 57, thread_id: 8,
                                         private_chat: true, clock: -> { now }, turn: turn)
    post = lambda do |_url, **, &consume|
      http = Net::HTTPOK.new('1.1', '200', 'OK')
      http['Content-Type'] = 'text/event-stream'
      send_event = lambda do |event|
        data = event.is_a?(String) ? event : event.to_json
        consume.call(HTTParty::ResponseFragment.new("data: #{data}\n\n", http, nil))
      end
      in_flight_drafts << Timeout.timeout(3) { drafts.pop }

      send_event.call(choices: [{ index: 0, delta: { content: 'Первые слова' } }])
      in_flight_drafts << Timeout.timeout(3) { drafts.pop }

      now = 1.0
      send_event.call(choices: [{ index: 0, delta: { content: ' ответа' } }])
      in_flight_drafts << Timeout.timeout(3) { drafts.pop }

      send_event.call(choices: [{ index: 0, delta: {}, finish_reason: 'stop' }])
      send_event.call('[DONE]')
      FakeResponse.new(200, {})
    end
    HTTPartyStub.with_post(post) do
      result = progress.track { master('openai').call_raw(progress: progress, &progress.method(:preview_answer)) }
      assert_equal 'Первые слова ответа', result.dig('choices', 0, 'message', 'content')
    end
    assert_equal [%w[thinking Думаю…], ['paragraph', 'Первые слова'], ['paragraph', 'Первые слова ответа']],
                 in_flight_drafts.map { |draft| draft.dig(:rich_message, :blocks, 0).values_at(:type, :text) }
    assert_equal [[33, 8, turn.draft_id]] * 3, in_flight_drafts.map { |draft| draft.values_at(:chat_id, :message_thread_id, :draft_id) }
    refute in_flight_drafts.any? { |draft| draft[:can_stop] }
  end

  def test_live_preview_contains_only_answer_text_and_stops_when_a_tool_appears
    events = [
      { choices: [{ index: 0, delta: { reasoning_content: 'private' } }] },
      { choices: [{ index: 0, delta: { content: 'Первые слова' } }] },
      { choices: [{ index: 0, delta: { content: ' ответа' } }] },
      { choices: [{ index: 0, delta: { tool_calls: [
        { index: 0, id: 'tool-1', function: { name: 'weather', arguments: '{"city":"Riga"}' } }
      ] }, finish_reason: 'tool_calls' }] },
      '[DONE]'
    ]
    previews = []

    streamed_post(events) do
      final = master('openai').call_raw(progress: ->(_phase) {}, &previews.method(:<<))
      assert_equal 'weather', final.dig('choices', 0, 'message', 'tool_calls', 0, 'function', 'name')
    end

    assert_equal [nil, 'Первые слова', 'Первые слова ответа', nil], previews
  end

  def test_invalid_tool_json_retries_once_before_dispatch
    events = [{ choices: [{ index: 0, delta: { tool_calls: [
      { index: 0, id: 'tool-1', function: { name: 'weather', arguments: '{' } }
    ] }, finish_reason: 'tool_calls' }] }, { choices: [], usage: { prompt_tokens: 8, completion_tokens: 2 } }, '[DONE]']
    streamed_post(events) do |_request, requests|
      assert_nil master('deepseek_override').call_raw(progress: ->(*) {}, tools: [{ type: 'function' }])
      assert_equal 2, requests.length
      assert_equal 16, ApiUsage.sum(:input_tokens)
    end
  end

  def test_openai_stream_reconstructs_text_reasoning_tools_and_usage
    events = [
      { choices: [{ index: 0, delta: { reasoning_content: 'внутренний текст' } }] },
      { choices: [{ index: 0, delta: { content: 'Привет', tool_calls: [
        { index: 0, id: 'tool-1', function: { name: 'weather', arguments: '{"city":' } }
      ] } }] },
      { choices: [{ index: 0, delta: { tool_calls: [
        { index: 0, function: { arguments: '"Москва"}' } }
      ] }, finish_reason: 'tool_calls' }] },
      { choices: [], usage: { prompt_tokens: 17, completion_tokens: 9 } },
      '[DONE]'
    ]
    phases = []
    streamed_post(events) do |request|
      result = master('deepseek_override').call_raw(progress: phases.method(:<<))
      message = result.dig('choices', 0, 'message')
      assert_equal 'Привет', message['content']
      assert_equal 'внутренний текст', message['reasoning_content']
      assert_equal 'tool-1', message.dig('tool_calls', 0, 'id')
      assert_equal({ 'city' => 'Москва' }, JSON.parse(message.dig('tool_calls', 0, 'function', 'arguments')))
      assert_equal({ 'include_usage' => true }, request.fetch('stream_options'))
      assert_equal true, request.fetch('stream')
    end

    assert_equal %i[thinking answer], phases.uniq
    assert_equal [17, 9], ApiUsage.first.values_at(:input_tokens, :output_tokens)
  end

  def test_anthropic_stream_preserves_thinking_signature_and_tool_input
    events = [
      { type: 'message_start', message: { usage: { input_tokens: 7 }, content: [] } },
      { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } },
      { type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'private' } },
      { type: 'content_block_delta', index: 0, delta: { type: 'signature_delta', signature: 'sig' } },
      { type: 'content_block_stop', index: 0 },
      { type: 'content_block_start', index: 1, content_block: { type: 'tool_use', id: 't', name: 'weather', input: {} } },
      { type: 'content_block_delta', index: 1, delta: { type: 'input_json_delta', partial_json: '{"city":"Рига"}' } },
      { type: 'content_block_stop', index: 1 },
      { type: 'message_delta', delta: { stop_reason: 'tool_use' }, usage: { output_tokens: 5 } },
      { type: 'message_stop' }
    ]
    streamed_post(events) do |request|
      result = master('agent').call_raw(progress: ->(_phase) {})
      assert_equal 'sig', result.dig('content', 0, 'signature')
      assert_equal 'private', result.dig('content', 0, 'thinking')
      assert_equal({ 'city' => 'Рига' }, result.dig('content', 1, 'input'))
      refute request.key?('stream_options')
    end
    assert_equal [7, 5], ApiUsage.first.values_at(:input_tokens, :output_tokens)
    events[6][:delta][:partial_json] = '[]'
    streamed_post(events) do |_request, requests|
      assert_nil master('agent').call_raw(progress: ->(*) {})
      assert_equal 2, requests.length
    end
  end

  def test_interrupted_stream_returns_no_completion
    events = [{ choices: [{ index: 0, delta: { content: 'partial' }, finish_reason: 'stop' }] }]
    streamed_post(events) do
      assert_nil master('openai').call_raw(progress: ->(_phase) {})
    end
    assert_equal 0, ApiUsage.count
  end

  def test_filtered_stream_discards_text_sent_before_refusal
    events = [
      { choices: [{ index: 0, delta: { content: 'filtered draft' } }] },
      { choices: [{ index: 0, delta: {}, finish_reason: 'content_filter' }] },
      '[DONE]'
    ]
    streamed_post(events) do
      assert_raises(GptMaster::RefusalError) { master('openai').call_raw(progress: ->(_phase) {}) }
    end
  end

  def test_provider_can_reject_streaming_and_receive_a_buffered_request
    requests = []
    post = lambda do |_url, body:, **|
      requests << JSON.parse(body)
      if requests.one?
        FakeResponse.new(400, { 'error' => { 'param' => 'stream_options' } })
      else
        FakeResponse.new(200, { 'choices' => [{ 'message' => { 'content' => 'ok' } }] })
      end
    end
    HTTPartyStub.with_post(post) do
      assert_equal 'ok', master('openai').call_raw(progress: ->(_phase) {}).dig('choices', 0, 'message', 'content')
    end
    assert_equal true, requests.first['stream']
    refute requests.last.key?('stream')
    refute requests.last.key?('stream_options')
  end

  def test_early_provider_stream_error_gets_one_buffered_text_request
    events = [
      { choices: [{ index: 0, delta: { reasoning_content: 'private' } }] },
      { error: { code: 'server_error' } }
    ]
    response = FakeResponse.new(200, { 'choices' => [{ 'message' => { 'content' => 'Recovered answer' } }] })

    streamed_post(events, buffered: response) do |_request, requests|
      reply = master('openai').call_raw(progress: ->(_phase) {})

      assert_equal 'Recovered answer', reply.dig('choices', 0, 'message', 'content')
      assert_equal 2, requests.length
      assert requests.first.fetch('stream')
      assert_equal requests.first.except('stream', 'stream_options'), requests.last
    end
  end

  def test_provider_stream_error_after_partial_text_does_not_repeat_the_request
    events = [
      { choices: [{ index: 0, delta: { content: 'partial' } }] },
      { error: { code: 'server_error' } }
    ]

    streamed_post(events) do
      assert_nil master('openai').call_raw(progress: ->(_phase) {})
    end
  end

  def test_in_stream_refusal_does_not_request_a_buffered_reply
    streamed_post([{ error: { code: 'content_policy_violation' } }]) do
      assert_raises(GptMaster::RefusalError) { master('openai').call_raw(progress: ->(_phase) {}) }
    end
  end

  def test_in_stream_rate_limit_does_not_request_a_buffered_reply
    streamed_post([{ error: { status: 429, type: 'rate_limit_error' } }]) do
      assert_nil master('openai').call_raw(progress: ->(_phase) {})
    end
  end

  def test_unclassified_and_rate_limited_stream_errors_stop_after_one_request
    [
      { error: { message: 'Rate limit exceeded' } },
      { status: 429, error: { code: 'server_error' } },
      { error: { code: 'unknown_error' } }
    ].each do |event|
      streamed_post([event]) do |_request, requests|
        assert_nil master('openai').call_raw(progress: ->(_phase) {})
        assert_equal 1, requests.length
      end
    end
  end

  def test_provider_stream_error_with_tools_enabled_does_not_repeat_the_request
    tool = { type: 'function', function: { name: 'weather', description: 'Get weather', parameters: {} } }
    streamed_post([{ error: { code: 'server_error' } }]) do
      assert_nil master('openai').call_raw(tools: [tool], progress: ->(_phase) {})
    end
  end

  def test_failed_buffered_recovery_does_not_retry_again
    response = FakeResponse.new(529, { 'error' => { 'type' => 'overloaded_error' } })

    streamed_post([{ error: { code: 'server_error' } }], buffered: response) do |_request, requests|
      assert_nil master('openai').call_raw(progress: ->(_phase) {})
      assert_equal 2, requests.length
    end
  end

  private

  def master(setting)
    GptMaster.new([{ role: 'user', content: 'request' }], setting: setting, report_errors: false)
  end

  def streamed_post(events, buffered: nil)
    request = {}
    requests = []
    post = lambda do |_url, body:, **, &consume|
      requests << JSON.parse(body)
      unless consume
        raise 'Unexpected buffered provider request' unless buffered && requests.length == 2

        return buffered
      end

      request.merge!(requests.last)
      http = Net::HTTPOK.new('1.1', '200', 'OK')
      http['Content-Type'] = 'text/event-stream; charset=utf-8'
      wire = events.map { |event| "data: #{event.is_a?(String) ? event : event.to_json}\r\n\r\n" }.join.b
      wire.bytes.each_slice(7) do |bytes|
        consume.call(HTTParty::ResponseFragment.new(bytes.pack('C*'), http, nil))
      end
      FakeResponse.new(200, {})
    end
    HTTPartyStub.with_post(post) { yield request, requests }
  end
end

class SplitCacheBreakTest < BotTest
  def test_marker_splits_into_system_and_user
    system, user = GptMaster.split_cache_break("A\n{CACHE_BREAK}\nB")
    assert_equal 'A', system
    assert_equal 'B', user
  end

  def test_no_marker_returns_nil_system
    system, user = GptMaster.split_cache_break("hello world")
    assert_nil system
    assert_equal 'hello world', user
  end

  def test_only_first_marker_splits
    system, user = GptMaster.split_cache_break("A{CACHE_BREAK}B{CACHE_BREAK}C")
    assert_equal 'A', system
    assert_equal "B{CACHE_BREAK}C", user
  end
end

class GptMasterAnthropicUsageTest < BotTest
  def test_call_records_usage_from_anthropic_response
    body = {
      'content' => [{ 'type' => 'text', 'text' => 'hi' }],
      'usage' => {
        'input_tokens' => 100, 'output_tokens' => 20,
        'cache_creation_input_tokens' => 50, 'cache_read_input_tokens' => 300,
      }
    }
    HTTPartyStub.with_response(FakeResponse.new(200, body)) do
      result = GptMaster.new([{ role: 'user', content: 'x' }],
                             chat_id: -1, purpose: 'agent').call
      assert_equal 'hi', result
    end

    assert_equal 1, ApiUsage.count
    row = ApiUsage.first
    assert_equal 100, row.input_tokens
    assert_equal 20,  row.output_tokens
    assert_equal 50,  row.cache_write_tokens
    assert_equal 300, row.cache_read_tokens
    assert_equal -1,  row.chat_id
    assert_equal 'agent', row.purpose
    assert_equal 'claude-sonnet-4-6', row.model
  end

  def test_call_raw_records_usage
    body = {
      'content' => [{ 'type' => 'text', 'text' => 'ok' }],
      'stop_reason' => 'end_turn',
      'usage' => { 'input_tokens' => 5, 'output_tokens' => 2,
                   'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 },
    }
    HTTPartyStub.with_response(FakeResponse.new(200, body)) do
      GptMaster.new([{ role: 'user', content: 'x' }],
                    chat_id: 42, purpose: 'agent').call_raw(tools: [])
    end
    assert_equal 1, ApiUsage.count
    assert_equal 42, ApiUsage.first.chat_id
  end

  def test_missing_usage_block_does_not_create_row
    body = { 'content' => [{ 'type' => 'text', 'text' => 'hi' }] }
    HTTPartyStub.with_response(FakeResponse.new(200, body)) do
      GptMaster.new([{ role: 'user', content: 'x' }],
                    chat_id: 1, purpose: 'agent').call
    end
    assert_equal 0, ApiUsage.count
  end

  def test_telemetry_failure_does_not_break_call
    body = {
      'content' => [{ 'type' => 'text', 'text' => 'hi' }],
      'usage' => { 'input_tokens' => 10, 'output_tokens' => 5,
                   'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 },
    }
    ApiUsage.stub(:record, ->(*_) { raise 'db down' }) do
      HTTPartyStub.with_response(FakeResponse.new(200, body)) do
        result = GptMaster.new([{ role: 'user', content: 'x' }],
                               chat_id: 1, purpose: 'agent').call
        assert_equal 'hi', result
      end
    end
  end
end

class GptMasterErrorReportingTest < BotTest
  def test_agent_provider_echo_stays_out_of_application_log
    logs = []
    client = GptMaster.new([], setting: 'openai', purpose: 'agent', report_errors: false)
    LOGGER.stub(:error, ->(message) { logs << message }) do
      HTTPartyStub.with_responses([
        FakeResponse.new(503, { 'error' => { 'message' => 'private echo' } }),
        FakeResponse.new(200, { 'choices' => [], 'echo' => 'private echo' })
      ]) do
        2.times { assert_nil client.call_raw(tools: []) }
      end
    end
    assert_equal 2, logs.size
    refute_includes logs.join, 'private echo'
  end

  def test_search_call_keeps_queries_and_provider_echoes_out_of_debug_logs
    before = GPT_LOGGER.messages.size
    logs = []
    client = GptMaster.new([{ role: 'user', content: 'search source content' }], setting: 'openai',
                           debug_dump: false, report_errors: false)
    LOGGER.stub(:error, ->(message) { logs << message }) do
      HTTPartyStub.with_responses([
        FakeResponse.new(503, { 'error' => { 'message' => 'search source content' } }),
        FakeResponse.new(200, { 'choices' => [], 'echo' => 'search source content' })
      ]) do
        assert_equal :provider_error, client.call_with_outcome.status
        assert_equal :invalid, client.call_with_outcome.status
      end
    end
    assert_equal before, GPT_LOGGER.messages.size
    assert_equal 2, logs.size
    refute_includes logs.join, 'search source content'
  end

  def test_search_http_deadline_bounds_the_structured_call
    client = GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai',
                           timeout: 0.02, debug_dump: false, report_errors: false)
    HTTParty.define_singleton_method(:post) { |*| Queue.new.pop }
    assert_equal :transport_error, client.call_with_outcome.status
  ensure
    HTTParty.singleton_class.remove_method(:post)
  end

  def test_non_200_response_enqueues_runtime_error_for_chat
    HTTPartyStub.with_response(FakeResponse.new(502, 'gateway failed')) do
      result = GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai',
                             chat_id: 91_001, purpose: 'agent').call_raw(tools: [])
      assert_nil result
    end

    event = BackgroundTask.where(task_type: 'agent_event', chat_id: 91_001).last
    refute_nil event
    assert_equal 'runtime_error', event.params_hash['event_type']
    assert_includes event.params_hash['summary'], 'gpt_master.call_raw'
  end

  def test_unusable_200_response_enqueues_runtime_error_for_chat
    HTTPartyStub.with_response(FakeResponse.new(200, { 'choices' => [] })) do
      result = GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai',
                             chat_id: 91_002, purpose: 'agent').call_raw(tools: [])
      assert_nil result
    end

    event = BackgroundTask.where(task_type: 'agent_event', chat_id: 91_002).last
    refute_nil event
    assert_includes event.params_hash['summary'], 'status=200'
  end

  def test_error_reporting_can_be_disabled_for_runtime_error_turn
    HTTPartyStub.with_response(FakeResponse.new(503, 'still down')) do
      result = GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai',
                             chat_id: 91_003, purpose: 'agent', report_errors: false).call_raw(tools: [])
      assert_nil result
    end

    assert_nil BackgroundTask.where(task_type: 'agent_event', chat_id: 91_003).last
  end
end

class GptMasterOpenAIUsageTest < BotTest
  def test_openai_response_cached_tokens_subtracted_from_input
    body = {
      'choices' => [{ 'message' => { 'content' => 'hi' }, 'finish_reason' => 'stop' }],
      'usage' => {
        'prompt_tokens' => 100, 'completion_tokens' => 20,
        'prompt_tokens_details' => { 'cached_tokens' => 40 },
      }
    }
    HTTPartyStub.with_response(FakeResponse.new(200, body)) do
      GptMaster.new([{ role: 'user', content: 'x' }],
                    setting: 'openai', chat_id: 7, purpose: 'main_chat').call
    end
    row = ApiUsage.first
    assert_equal 60, row.input_tokens        # prompt(100) - cached(40)
    assert_equal 20, row.output_tokens
    assert_equal 40, row.cache_read_tokens
    assert_equal 0,  row.cache_write_tokens
  end
end

class GptMasterTextOutcomeTest < BotTest
  def test_text_and_provider_model_are_available_on_success
    body = openai_body(content: 'Use a slogan that says "I cannot help it"')
    body['model'] = 'actual-model'
    result = outcome(FakeResponse.new(200, body))

    assert_equal :ok, result.status
    assert_equal 'Use a slogan that says "I cannot help it"', result.text
    assert_equal 'actual-model', result.model
    assert_equal 'stop', result.stop_reason
  end

  def test_openai_refusals_take_precedence_over_missing_or_partial_content
    bodies = [
      openai_body(content: nil, refusal: 'Provider declined'),
      openai_body(content: 'partial content', stop: 'content_filter'),
      { 'choices' => [{ 'finish_reason' => 'content_filter' }] },
    ]
    bodies.each do |body|
      result = outcome(FakeResponse.new(200, body))
      assert_equal :refused, result.status
      assert_nil result.text
    end
  end

  def test_anthropic_refusals_use_explicit_stop_and_content_metadata
    [
      { 'stop_reason' => 'refusal', 'content' => [{ 'type' => 'text', 'text' => 'partial' }] },
      { 'content' => [{ 'type' => 'refusal' }] },
    ].each do |body|
      result = outcome(FakeResponse.new(200, body), setting: 'main')
      assert_equal :refused, result.status
      assert_nil result.text
      assert_equal 'claude-sonnet-4-6', result.model
    end
  end

  def test_structured_anthropic_result_preserves_multiple_text_blocks
    body = { 'stop_reason' => 'end_turn', 'content' => [
      { 'type' => 'text', 'text' => '<lyrics>First</lyrics>' },
      { 'type' => 'text', 'text' => '<tags>Second</tags>' },
    ] }
    result = outcome(FakeResponse.new(200, body), setting: 'main')
    assert_equal :ok, result.status
    assert_equal '<lyrics>First</lyrics><tags>Second</tags>', result.text
  end

  def test_blank_malformed_and_truncated_responses_are_distinct
    assert_equal :blank, outcome(FakeResponse.new(200, openai_body(content: '  '))).status
    assert_equal :invalid, outcome(FakeResponse.new(200, { 'choices' => [] })).status
    assert_equal :invalid, outcome(FakeResponse.new(200, openai_body(content: false))).status
    result = outcome(FakeResponse.new(200, openai_body(content: 'partial', stop: 'length')))
    assert_equal :invalid, result.status
    assert_equal 'partial', result.text
    assert_equal 'length', result.stop_reason
  end

  def test_http_policy_rejection_and_provider_errors_are_distinct
    response = FakeResponse.new(400, { 'error' => { 'code' => 'content_policy_violation' } })
    assert_equal :refused, outcome(response).status
    response = FakeResponse.new(400, { 'error' => { 'type' => 'content_filter' } })
    assert_equal :refused, outcome(response).status
    assert_equal :provider_error, outcome(FakeResponse.new(503, { 'error' => 'unavailable' })).status
  end

  def test_structured_overload_returns_to_worker_without_sleeping
    HTTPartyStub.with_responses([FakeResponse.new(529, 'overloaded')]) do
      assert_equal :provider_error, client.call_with_outcome.status
    end
  end

  def test_structured_transport_failure_does_not_change_legacy_exception_contract
    HTTParty.define_singleton_method(:post) { |*_| raise Net::ReadTimeout }
    assert_equal :transport_error, client.call_with_outcome.status
    assert_raises(Net::ReadTimeout) { client.call }
  ensure
    HTTParty.singleton_class.remove_method(:post)
  end

  def test_legacy_call_still_returns_text_for_partial_and_sentinel_for_invalid_response
    HTTPartyStub.with_response(FakeResponse.new(200, openai_body(content: 'partial', stop: 'length'))) do
      assert_equal 'partial', client.call
    end
    HTTPartyStub.with_response(FakeResponse.new(200, { 'choices' => [] })) do
      assert_equal 'жпт не жпт', client.call
    end
  end

  private

  def client(setting: 'openai')
    GptMaster.new([{ role: 'user', content: 'hi' }], setting: setting)
  end

  def outcome(response, setting: 'openai')
    HTTPartyStub.with_response(response) { client(setting: setting).call_with_outcome }
  end

  def openai_body(content:, refusal: nil, stop: 'stop')
    { 'choices' => [{ 'message' => { 'content' => content, 'refusal' => refusal }, 'finish_reason' => stop }] }
  end
end

class GptMasterBodyBuildingTest < BotTest
  def test_strict_schema_is_opt_in_and_specific_to_openai
    schema = { name: 'suno_tags', strict: true, schema: { type: 'object' } }
    body = GptMaster.new([], setting: 'openai_reasoning', json_schema: schema).send(:build_body)
    assert_equal({ type: 'json_schema', json_schema: schema }, body[:response_format])
    assert_equal 'low', body[:reasoning_effort]
    refute GptMaster.new([], setting: 'openai_reasoning').send(:build_body).key?(:response_format)
    %w[deepseek_override main].each do |setting|
      refute GptMaster.new([], setting: setting, json_schema: schema).send(:build_body).key?(:response_format)
    end
  end

  def test_agent_web_proposals_and_tool_results_follow_debug_log_switch
    gpt = GptMaster.new([], setting: 'openai', purpose: 'agent')
    GPT_LOGGER.messages.clear
    responses = [{ 'content' => [{ 'name' => 'fetch_page', 'input' => { 'url' => 'https://example.org/article' } }] },
      { 'choices' => [{ 'message' => { 'tool_calls' => [{ 'function' => { 'name' => 'google_search', 'arguments' => '{"query":"news"}' } }] } }] }]
    body = { messages: [{ role: 'tool', content: '{"page_text":"full text"}' }] }
    previous = Settings.chat_gpt['debug_log']
    [true, false].each do |enabled|
      Settings.chat_gpt['debug_log'] = enabled
      responses.each { |response| gpt.send(:dump_gpt, method: 'call_raw', body: body, response: response, stop: 'tool_calls', took_ms: 10) }
    end
    logs = GPT_LOGGER.messages.map { |line| JSON.parse(line) }
    assert_equal responses, logs.map { |row| row['response'] }
    assert_equal body[:messages].first[:content], logs.last.dig('request', 'messages', 0, 'content')
  ensure
    previous.nil? ? Settings.chat_gpt.delete('debug_log') : Settings.chat_gpt['debug_log'] = previous
  end

  def test_structured_dump_keeps_per_call_latency
    GPT_LOGGER.messages.clear
    HTTParty.define_singleton_method(:post) do |_url, _opts|
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'ok' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai',
                    chat_id: 1, purpose: 'agent').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    dump = JSON.parse(GPT_LOGGER.messages.last)
    assert_kind_of Integer, dump['took_ms']
    assert_operator dump['took_ms'], :>=, 0
  end

  def test_anthropic_body_includes_system_with_cache_control_when_given
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'content' => [{ 'type' => 'text', 'text' => 'k' }],
        'usage' => { 'input_tokens' => 1, 'output_tokens' => 1,
                     'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], system_prompt: 'STATIC',
                    chat_id: 1, purpose: 'agent').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    sys = captured['system']
    assert_kind_of Array, sys
    assert_equal 'STATIC', sys.first['text']
    assert_equal 'ephemeral', sys.first['cache_control']['type']
  end

  def test_anthropic_body_omits_system_when_not_given
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'content' => [{ 'type' => 'text', 'text' => 'k' }],
        'usage' => { 'input_tokens' => 1, 'output_tokens' => 1,
                     'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], chat_id: 1, purpose: 'agent').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    refute captured.key?('system')
  end

  def test_last_tool_gets_cache_control_on_anthropic_call_raw
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'content' => [{ 'type' => 'text', 'text' => 'done' }],
        'stop_reason' => 'end_turn',
        'usage' => { 'input_tokens' => 1, 'output_tokens' => 1,
                     'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 })
    end
    begin
      tools = [{ name: 'a', description: 'a' }, { name: 'b', description: 'b' }]
      GptMaster.new([{ role: 'user', content: 'hi' }], chat_id: 1, purpose: 'agent')
               .call_raw(tools: tools)
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    assert_equal 'ephemeral', captured['tools'].last['cache_control']['type']
    refute captured['tools'].first.key?('cache_control')
  end

  def test_openai_body_uses_system_role_message
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai',
                    system_prompt: 'STATIC', chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    refute captured.key?('system')
    assert_equal 'system', captured['messages'].first['role']
    assert_equal 'STATIC', captured['messages'].first['content']
  end

  def test_legacy_thinking_budget_serializes_to_enabled_shape
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'content' => [{ 'type' => 'text', 'text' => 'k' }],
        'usage' => { 'input_tokens' => 1, 'output_tokens' => 1,
                     'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'legacy_thinking',
                    chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    assert_equal 'enabled', captured['thinking']['type']
    assert_equal 1600,      captured['thinking']['budget_tokens']
    refute captured.key?('output_config')
  end

  def test_new_adaptive_thinking_passes_through_verbatim_plus_output_config
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'content' => [{ 'type' => 'text', 'text' => 'k' }],
        'usage' => { 'input_tokens' => 1, 'output_tokens' => 1,
                     'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'adaptive_thinking',
                    chat_id: 1, purpose: 'agent').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    assert_equal 'adaptive', captured['thinking']['type']
    refute captured['thinking'].key?('budget_tokens'), 'adaptive mode must not include legacy budget_tokens'
    assert_equal 'high', captured['output_config']['effort']
  end

  def test_openai_tools_do_not_get_cache_control
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    begin
      tools = [{ name: 'a' }, { name: 'b' }]
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai',
                    chat_id: 1, purpose: 'main_chat').call_raw(tools: tools)
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    assert captured['tools'].none? { |t| t.key?('cache_control') }
  end

  def test_openai_branch_passes_through_thinking_when_set
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'deepseek_thinking',
                    chat_id: 1, purpose: 'agent').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    assert_equal 'enabled', captured['thinking']['type']
    refute captured['thinking'].key?('budget_tokens'),
      'DeepSeek thinking shape is bare {type: enabled}, no Anthropic-style budget_tokens'
  end

  def test_no_tool_turn_omits_empty_array_on_the_wire
    captured = nil
    post = lambda do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200, 'choices' => [{ 'message' => { 'content' => 'ok' }, 'finish_reason' => 'stop' }])
    end
    HTTPartyStub.with_post(post) do
      client = GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai', system_prompt: 'Be brief.')
      assert_equal 'ok', client.call_raw(tools: []).dig('choices', 0, 'message', 'content')
    end
    refute captured.key?('tools')
  end

  def test_extraction_can_disable_extended_thinking_per_request
    messages = [{ role: 'user', content: 'extract' }]
    extract = GptMaster.new(messages, setting: 'deepseek_thinking', extended_thinking: false)
    audit = GptMaster.new(messages, setting: 'deepseek_thinking')
    assert_equal 'disabled', extract.send(:build_body)[:thinking][:type]
    assert_equal 'enabled', audit.send(:build_body)[:thinking][:type]
  end

  # max_tokens used to be sent only to Anthropic; OpenAI-compatible providers
  # fell back to their default (DeepSeek thinking: 65,536 incl. reasoning).
  def test_openai_branch_sends_the_configured_token_limit
    bodies = []
    HTTParty.define_singleton_method(:post) do |_url, opts|
      bodies << JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'deepseek_capped', chat_id: 1, purpose: 'agent').call
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai', chat_id: 1, purpose: 'agent').call
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai_reasoning', chat_id: 1, purpose: 'image_prompt').call
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'deepseek_override', chat_id: 1, purpose: 'image_prompt').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    assert_equal 32000, bodies[0]['max_tokens']
    refute bodies[1].key?('max_tokens'), 'no max_tokens configured → provider default, not a guessed value'
    refute bodies[2].key?('max_tokens')
    assert_equal 2048, bodies[2]['max_completion_tokens']
    assert_equal 'low', bodies[2]['reasoning_effort']
    assert_equal 'deepseek-flash', bodies[3]['model']
    assert_equal 768, bodies[3]['max_tokens']
    refute bodies[3].key?('max_completion_tokens')
    refute bodies[3].key?('reasoning_effort')
  end

  def test_openai_branch_omits_thinking_when_not_set
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai',
                    chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    refute captured.key?('thinking'),
      'openai-compatible body must not include thinking when @thinking is nil'
  end

  # Cost-tracking insurance against future API drift: if a provider ever splits
  # reasoning_tokens OUT of completion_tokens (OpenAI o-series convention),
  # extract_usage must derive output from total - prompt so reasoning is still
  # billed. Today DeepSeek folds reasoning INTO completion_tokens, so this
  # branch is a no-op — the test locks in the safety net.
  def test_openai_extract_usage_handles_reasoning_split_from_completion
    HTTParty.define_singleton_method(:post) do |_url, _opts|
      # total > prompt + completion → reasoning is separate. Output should be total-prompt.
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 100, 'completion_tokens' => 30, 'total_tokens' => 200,
                     'completion_tokens_details' => { 'reasoning_tokens' => 70 } })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai',
                    chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    row = ApiUsage.last
    assert_equal 100, row.input_tokens
    assert_equal 100, row.output_tokens, 'output should be total(200) - prompt(100) = 100, not raw completion=30'
  end

  def test_openai_extract_usage_uses_completion_when_total_matches
    HTTParty.define_singleton_method(:post) do |_url, _opts|
      # total == prompt + completion → reasoning already in completion (DeepSeek today).
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 100, 'completion_tokens' => 50, 'total_tokens' => 150,
                     'completion_tokens_details' => { 'reasoning_tokens' => 20 } })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'hi' }], setting: 'openai',
                    chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    row = ApiUsage.last
    assert_equal 50, row.output_tokens, 'output should be completion=50 (no double-count of reasoning_tokens)'
  end

  # Anthropic-format vision blocks must be auto-translated to OpenAI format
  # for any openai-compat provider (Grok, DeepSeek vision-capable, OpenAI).
  def test_openai_branch_converts_anthropic_vision_block_to_image_url
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'a husky' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 100, 'completion_tokens' => 5 })
    end
    anthropic_msg = [{
      role: 'user',
      content: [
        { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: 'ABCDEF' } },
        { type: 'text', text: 'what is this?' },
      ],
    }]
    begin
      GptMaster.new(anthropic_msg, setting: 'openai', chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    block = captured['messages'].first['content'].find { |b| b['type'] == 'image_url' }
    assert block, 'image block must be converted to image_url type'
    assert_equal 'data:image/jpeg;base64,ABCDEF', block['image_url']['url']
    text = captured['messages'].first['content'].find { |b| b['type'] == 'text' }
    assert_equal 'what is this?', text['text'], 'text blocks pass through unchanged'
    assert(captured['messages'].first['content'].none? { |b| b['type'] == 'image' },
      'no Anthropic-style image blocks should reach the openai wire')
  end

  def test_openai_branch_passes_through_string_content_messages
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    begin
      GptMaster.new([{ role: 'user', content: 'plain text' }], setting: 'openai',
                    chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    assert_equal 'plain text', captured['messages'].first['content'],
      'string-content messages must pass through the conversion unchanged'
  end

  def test_openai_branch_handles_string_keyed_anthropic_image_block
    # Provider responses come back parsed as JSON (string keys). Make sure
    # conversion handles both symbol and string keys on the input.
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'k' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    string_keyed = [{
      'role' => 'user',
      'content' => [
        { 'type' => 'image', 'source' => { 'type' => 'base64', 'media_type' => 'image/png', 'data' => 'XYZ' } },
        { 'type' => 'text', 'text' => 'go' },
      ],
    }]
    begin
      GptMaster.new(string_keyed, setting: 'openai', chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    block = captured['messages'].first['content'].find { |b| b['type'] == 'image_url' }
    assert_equal 'data:image/png;base64,XYZ', block['image_url']['url']
  end

  # Multi-iteration regression: when an assistant turn with tool_calls + nil
  # content gets appended back into @messages, the conversion helper must
  # tolerate `content: nil` and not crash. Mirrors what Agent::Runner does on
  # its second iteration with openai api_type.
  def test_openai_branch_passes_through_assistant_message_with_nil_content
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'choices' => [{ 'message' => { 'content' => 'final' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end
    history = [
      { role: 'user',
        content: [
          { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: 'ZZZ' } },
          { type: 'text',  text: 'see this' },
        ] },
      { 'role' => 'assistant', 'content' => nil,
        'tool_calls' => [{ 'id' => 'call_1', 'type' => 'function',
                           'function' => { 'name' => 'echo', 'arguments' => '{}' } }] },
      { role: 'tool', tool_call_id: 'call_1', content: 'echoed' },
    ]
    begin
      GptMaster.new(history, setting: 'openai', chat_id: 1, purpose: 'main_chat').call
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    # User turn 0: image converted
    assert_equal 'data:image/jpeg;base64,ZZZ',
      captured['messages'][0]['content'].find { |b| b['type'] == 'image_url' }['image_url']['url']
    # Assistant turn 1: content stays nil, tool_calls preserved
    assert_nil captured['messages'][1]['content']
    assert_equal 'echo', captured['messages'][1]['tool_calls'][0]['function']['name']
    # Tool turn 2: string content passes through
    assert_equal 'echoed', captured['messages'][2]['content']
  end
end

class GptMasterErrorBodyTest < BotTest
  def test_call_raw_returns_control_to_the_agent_on_transport_failure
    HTTParty.define_singleton_method(:post) { |*_| raise Net::ReadTimeout }
    client = GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai',
                           chat_id: 1, purpose: 'agent', report_errors: false)
    assert_nil client.call_raw(tools: [])
  ensure
    HTTParty.singleton_class.remove_method(:post)
  end

  # Regression: Grok/xAI sometimes returns a non-200 with a bare-string body
  # (or a JSON string literal), which HTTParty parses into a Ruby String. The
  # error-log line called #dig on it, raising `TypeError: String does not have
  # #dig method` — turning a routine API failure into an unhandled crash that
  # propagated out of call_raw. Both call paths must degrade gracefully instead.
  def test_call_raw_returns_nil_on_non200_with_string_body
    HTTPartyStub.with_response(FakeResponse.new(500, 'upstream exploded')) do
      result = GptMaster.new([{ role: 'user', content: 'x' }],
                             setting: 'openai', chat_id: 1, purpose: 'agent').call_raw(tools: [])
      assert_nil result
    end
  end

  def test_call_returns_fallback_on_non200_with_string_body
    HTTPartyStub.with_response(FakeResponse.new(500, 'upstream exploded')) do
      result = GptMaster.new([{ role: 'user', content: 'x' }],
                             setting: 'openai', chat_id: 1, purpose: 'main_chat').call
      assert_equal 'жпт не жпт', result
    end
  end

  # Sibling failure mode: a non-JSON body (HTML 502 page, plain-text proxy
  # error) under a JSON content-type makes HTTParty's #parsed_response itself
  # raise JSON::ParserError — error_message must swallow it and fall back to the
  # raw body rather than letting it propagate out of call/call_raw.
  def test_call_raw_returns_nil_when_parsed_response_raises
    raising = Object.new
    def raising.code; 502; end
    def raising.body; '<html>502 Bad Gateway</html>'; end
    def raising.parsed_response; raise JSON::ParserError, 'unexpected token'; end
    HTTPartyStub.with_response(raising) do
      result = GptMaster.new([{ role: 'user', content: 'x' }],
                             setting: 'openai', chat_id: 1, purpose: 'agent').call_raw(tools: [])
      assert_nil result
    end
  end

  # Hash error bodies still get their nested error.message extracted for the log.
  def test_call_raw_distinguishes_content_filter_rejections_from_operational_errors
    [{ 'message' => 'The request was rejected by a content safety filter.' }, { 'type' => 'content_filter' }].each do |error|
      HTTPartyStub.with_response(FakeResponse.new(400, { 'error' => error })) do
        assert_raises(GptMaster::RefusalError) do
          GptMaster.new([{ role: 'user', content: 'hello' }], setting: 'openai', chat_id: 1, purpose: 'agent').call_raw
        end
      end
    end
    assert_empty BackgroundTask.where(chat_id: 1, task_type: 'agent_event')
  end

  def test_call_raw_raises_typed_balance_error_without_enqueuing_failure_event
    HTTPartyStub.with_response(FakeResponse.new(402, { 'error' => { 'message' => 'Insufficient Balance' } })) do
      assert_raises(GptMaster::BalanceError) do
        GptMaster.new([{ role: 'user', content: 'x' }],
                      setting: 'openai', chat_id: 1, purpose: 'agent').call_raw(tools: [])
      end
      assert_empty BackgroundTask.where(chat_id: 1, task_type: 'agent_event')
    end
  end
end

# Prod 2026-09-02: a 200 whose body wasn't a JSON object crashed the agent
# turn with NoMethodError on `.dig`. A 200 without a usable body must take the
# same failure path as a non-200.
class GptMasterUnusable200Test < BotTest
  def test_string_body_200
    HTTPartyStub.with_response(FakeResponse.new(200, '<html>gateway</html>')) do
      assert_nil GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai', chat_id: 1, purpose: 'agent').call_raw(tools: [])
      assert_equal 'жпт не жпт', GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai', chat_id: 1, purpose: 'agent').call
    end
  end

  def test_unparseable_body_200
    raising = Object.new
    def raising.code; 200; end
    def raising.body; 'not json'; end
    def raising.parsed_response; raise JSON::ParserError, 'unexpected token'; end
    HTTPartyStub.with_response(raising) do
      assert_nil GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai', chat_id: 1, purpose: 'agent').call_raw(tools: [])
    end
  end

  def test_hash_without_choices_200_openai
    HTTPartyStub.with_response(FakeResponse.new(200, { 'object' => 'error', 'usage' => {} })) do
      assert_nil GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai', chat_id: 1, purpose: 'agent').call_raw(tools: [])
      assert_equal 'жпт не жпт', GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai', chat_id: 1, purpose: 'agent').call
    end
  end

  def test_hash_without_content_200_anthropic
    HTTPartyStub.with_response(FakeResponse.new(200, { 'type' => 'error' })) do
      assert_nil GptMaster.new([{ role: 'user', content: 'x' }], setting: 'agent', chat_id: 1, purpose: 'agent').call_raw(tools: [])
    end
  end

  def test_empty_choices_200_openai
    HTTPartyStub.with_response(FakeResponse.new(200, { 'choices' => [] })) do
      assert_nil GptMaster.new([{ role: 'user', content: 'x' }], setting: 'openai', chat_id: 1, purpose: 'agent').call_raw(tools: [])
    end
  end

  # Positive controls: legitimate shapes a tighter check must never reject.
  def assert_passes_through(setting, body)
    HTTPartyStub.with_response(FakeResponse.new(200, body)) do
      assert_equal body, GptMaster.new([{ role: 'user', content: 'x' }], setting: setting, chat_id: 1, purpose: 'agent').call_raw(tools: [])
    end
  end

  def test_well_formed_text_reply_passes
    assert_passes_through('openai', { 'choices' => [{ 'message' => { 'content' => 'ok' }, 'finish_reason' => 'stop' }] })
  end

  def test_openai_tool_calls_with_nil_content_passes
    assert_passes_through('openai', { 'choices' => [{ 'message' => { 'content' => nil, 'tool_calls' => [
      { 'id' => 't1', 'type' => 'function', 'function' => { 'name' => 'weather', 'arguments' => '{}' } }] },
      'finish_reason' => 'tool_calls' }] })
  end

  def test_deepseek_truncated_reasoning_passes
    assert_passes_through('openai', { 'choices' => [{ 'message' => { 'content' => '', 'reasoning_content' => '…' },
                                                       'finish_reason' => 'length' }] })
  end

  def test_anthropic_tool_use_or_thinking_only_passes
    assert_passes_through('agent', { 'content' => [{ 'type' => 'tool_use', 'id' => 't', 'name' => 'x', 'input' => {} }],
                                     'stop_reason' => 'tool_use' })
    assert_passes_through('agent', { 'content' => [{ 'type' => 'thinking', 'thinking' => '…' }], 'stop_reason' => 'max_tokens' })
  end
end

class GptMasterClassMethodsTest < BotTest
  def test_ask_does_not_split_cache_break
    captured = nil
    HTTParty.define_singleton_method(:post) do |_url, opts|
      captured = JSON.parse(opts[:body])
      FakeResponse.new(200,
        'content' => [{ 'type' => 'text', 'text' => 'k' }],
        'usage' => { 'input_tokens' => 1, 'output_tokens' => 1,
                     'cache_creation_input_tokens' => 0, 'cache_read_input_tokens' => 0 })
    end
    begin
      GptMaster.ask('hi', prompt: 'Do: {REQUEST}', chat_id: 1, purpose: 'translate')
    ensure
      HTTParty.singleton_class.remove_method(:post) rescue nil
    end
    refute captured.key?('system')
    assert_equal 'translate', ApiUsage.first.purpose
  end
end
