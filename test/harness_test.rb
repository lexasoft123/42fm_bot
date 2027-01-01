require_relative 'test_helper'
require 'ostruct'
require 'telegram/bot'
require_relative '../lib/settings'
require_relative '../lib/message_responder'
require_relative '../lib/agent_v2/harness'
require_relative '../lib/task_runner'
require_relative '../lib/task_handlers/agent_wakeup_handler'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

class HarnessTest < BotTest
  CHAT = -743
  TEXT = 'Нарисуй рыжего кота'.freeze

  def setup
    super
    Settings.instance_variable_set(:@_settings, OpenStruct.new(
      chat_gpt: { 'context_messages_size' => 10 }, telegram: { 'token' => '42:fake' },
      auth: { 'rate_limits' => {}, 'super_admins' => [] }, knowledge: { 'extract_every' => 100 }, suno: {},
      image_gen: { 'models' => { 'wan-2.7' => { 'edit' => 'fake/wan-edit' } } }))
    @chat = Chat.create!(chat_id: CHAT, authorized: true, agent_engine: 'harness')
    @user = User.create!(uid: 7, name: 'kat', role: 'member')
    @requests = []
    @id = 0
  end

  def origin(text = TEXT)
    Message.create!(chat_id: CHAT, message_id: 100, user_uid: @user.uid, role: 'user', body: text)
  end

  def proposal(name, args, id: nil)
    { 'id' => id || "call_#{@id += 1}", 'type' => 'function',
      'function' => { 'name' => name, 'arguments' => args.to_json } }
  end

  def reply(*calls, text: nil)
    { 'choices' => [{ 'message' => { 'role' => 'assistant', 'content' => text, 'tool_calls' => calls },
      'finish_reason' => calls.empty? ? 'stop' : 'tool_calls' }] }
  end

  def discover(*names)
    reply(proposal('load_tools', { names: names }))
  end

  def scripted(*responses, api: 'openai')
    factory = lambda do |messages, **options|
      instance = Object.new
      calls = @requests
      instance.define_singleton_method(:call_raw) do |tools:, **|
        calls << { messages: messages.dup, tools: tools, options: options }
        raise 'Unexpected provider request' if responses.empty?
        raw = responses.shift
        raw.respond_to?(:call) ? raw.call : raw
      end
      instance
    end
    GptMaster.stub(:resolve_setting, { api_type: api }) do
      GptMaster.stub(:new, factory) { yield }
    end
  end

  def answer(*responses, text: TEXT, api: 'openai', **options)
    scripted(*responses, api: api) do
      @engine = Agent.engine_for(CHAT).new(text: text, context: '[]', chat_id: CHAT, user: @user,
        requester_uid: 7, message_id: 100, radio: nil, **options)
      @engine.run
    end
  end

  def dispatched
    @engine.last_turn_metrics[:dispatched]
  end

  def test_personality_is_literal_system_text_and_never_replaces_the_fixed_rules
    style = 'Ехидный голос <%= raise %> {REQUEST}'
    Settings.chat_gpt['harness_personality'] = style
    Settings.chat_gpt['agent_prompt'] = 'Legacy only'
    assert_equal 'Привет', answer(reply(text: 'Привет'), tools_enabled: false)
    prompt = @requests.last.dig(:options, :system_prompt)
    assert_includes prompt, style
    assert_includes prompt, 'Не выдумывай факты'
    assert_includes prompt, 'сверяй числа и расчёты'
    assert_includes prompt, 'Для перевода выдай только перевод'
    refute_includes prompt, 'Legacy only'
    refute_includes @requests.last[:messages].to_json, style

    answer(reply(text: 'ok'), user_initiated: false)
    refute_includes @requests.last.dig(:options, :system_prompt), style
    Settings.chat_gpt['harness_personality'] = ''
    answer(reply(text: 'ok'), tools_enabled: false)
    assert_equal AgentV2::HarnessContext::SYSTEM, @requests.last.dig(:options, :system_prompt)
  end

  def test_real_dispatch_preserves_clarification_and_does_not_infer_image_call
    refute_includes AgentV2::Harness.ancestors, Agent::Turn
    message = OpenStruct.new(text: "бот #{TEXT}", message_id: 100, date: Time.now.to_i,
      chat: OpenStruct.new(id: CHAT, type: 'supergroup'), from: OpenStruct.new(id: 7, is_bot: false))
    responder = MessageResponder.new(bot: nil, message: message, radio: nil)
    responder.define_singleton_method(:report_response_error) { |error| raise error }
    responder.define_singleton_method(:deliver_response) { |result| result }
    scripted(reply(text: 'Какого цвета?')) { assert_equal 'Какого цвета?', responder.respond.payload }
    assert_equal 1, @requests.size
    assert_equal ['load_tools'], @requests.first[:tools].map { |d| AgentV2::Tools.tool_name(d) }
    assert_empty BackgroundTask.all
  end

  def test_event_silence_is_a_typed_control_and_literal_text_survives
    dismiss = reply(proposal('dismiss_event', {}))
    assert_equal '', answer(dismiss, user_initiated: false)
    assert_equal 'silent', @engine.last_turn_metrics[:status]
    names = @requests.last[:tools].first.dig(:function, :parameters, :properties, 'names', :items, :enum)
    assert_equal ['calculate'], names
    assert_equal '(skip)', answer(reply(text: '(skip)'))
    assert_equal 'ok', answer(dismiss, reply(text: 'ok'))
    assert_empty dispatched
  end

  def test_visible_blocks_and_literal_content_survive
    raw = { 'content' => [{ 'type' => 'text', 'text' => 'Первая часть' },
      { 'type' => 'thinking', 'thinking' => 'private' }, { 'type' => 'text', 'text' => 'Вторая часть' }] }
    assert_equal "Первая часть\nВторая часть", answer(raw, api: 'anthropic')
    ['Analysis: data are missing.', '{"task_id": 42}', '«вернусь через минуту»',
     'Задача на собеседовании — обрабатывать события в очереди.'].each do |text|
      assert_equal text, answer(reply(text: text))
    end
    assert_equal 5, @requests.size
  end

  def test_anthropic_batch_results_are_grouped_and_ordered
    select = { 'content' => [{ 'type' => 'tool_use', 'id' => 'load', 'name' => 'load_tools',
      'input' => { 'names' => ['calculate'] } }] }
    calls = [2, 3].map do |n|
      { 'type' => 'tool_use', 'name' => 'calculate', 'id' => "id#{n}",
        'input' => { 'operation' => 'add', 'operands' => [n, 1] } }
    end
    answer(select, { 'content' => calls }, { 'content' => [{ 'type' => 'text', 'text' => 'ok' }] }, api: 'anthropic')
    assert_equal %w[3.0 4.0], @requests.last[:messages].last[:content].map { |r| r[:content] }
    assert_equal 2, dispatched['calculate']
  end

  def test_public_query_and_graph_answer_are_unmodified_without_review
    seen = []
    handler = ->(args, _) { seen << args.fetch('query'); 'data' }
    text = "График\n[источник](https://example.org/a_(b))"
    Agent::ToolRegistry.find('google_search').stub(:handler, -> { handler }) do
      assert_equal text, answer(discover('google_search'),
        reply(proposal('google_search', { query: 'Ерофеев', media_type: 'text' })), reply(text: text), text: 'Найди Ерофеева')
    end
    assert_equal ['Ерофеев'], seen
    assert_equal 3, @requests.size
  end

  def test_rejects_malformed_batch_before_first_effect_and_mixed_discovery
    origin
    draw = proposal('generate_image', { prompt: 'кот' })
    answer(discover('generate_image'), reply(draw, proposal('calculate', {})), reply(text: 'no'))
    assert_empty dispatched
    answer(reply(draw, proposal('load_tools', { names: ['generate_image'] })), reply(text: 'no'))
    assert_empty dispatched
    output = answer(discover('generate_image'), reply(draw, proposal('load_tools', { names: ['task_status'] })),
      reply(text: 'Готово и доставлено.'))
    assert_equal 'Запрос отклонён до запуска. Новых задач не создано.', output
    assert_empty dispatched
    assert_empty BackgroundTask.all
  end

  def comic_calls(count = 6, quote: 'серию комиксов')
    Array.new(count) { |i| proposal('generate_image', { prompt: "Страница #{i + 1}", routing: { series: quote } }) }
  end

  def test_comic_series_has_six_distinct_slots_one_card_and_stable_replay
    text = 'Сделай серию комиксов'
    origin(text)
    calls = comic_calls
    result = answer(discover('generate_image'), reply(*calls), reply(*comic_calls), reply(text: 'Всё готово!'),
      text: text, telegram_job_status: { thread_id: nil })
    assert_empty result
    assert @requests.all? { |request| request.dig(:options, :debug_dump) }
    jobs = TelegramJobStatus.sole.jobs.order(:id).to_a
    assert_equal (0...6).to_a, jobs.map { |job| job.params_hash['harness_output'] }
    assert_equal (1..6).map { |i| "Страница #{i}" }, jobs.map { |job| job.params_hash['prompt'] }
    assert_equal 6, jobs.map(&:paid_retry_key).uniq.size
    assert_equal 6, dispatched['generate_image']
    results = @requests[2][:messages].last(6)
    assert_equal calls.map { |c| c['id'] }, results.map { |r| r[:tool_call_id] }
    assert_equal jobs.map(&:id), results.map { |r| JSON.parse(r[:content])['task_id'] }
    answer(discover('generate_image'), reply(*comic_calls), reply(text: 'ok'), text: text)
    assert_equal 6, BackgroundTask.count
    answer(discover('generate_image'), reply(*comic_calls(3)), reply(text: 'ok'), text: text)
    assert_equal 6, BackgroundTask.count
    assert_equal 3, @engine.last_turn_metrics[:denied]['queue_rejected']
  end

  def test_malformed_or_unbound_series_cannot_partially_charge
    text = 'Сделай серию комиксов'
    origin(text)
    image = ->(prompt) { proposal('generate_image', { prompt: prompt }) }
    [comic_calls(9), comic_calls(1), comic_calls(2, quote: 'чужая просьба'), comic_calls(2) + [image.call('X')],
      comic_calls(1) + comic_calls(1), [image.call('A'), image.call('B')],
      [image.call('A'), proposal('generate_image', { prompt: 'B', routing: { source: 900 } })]].each do |calls|
      result = answer(discover('generate_image'), reply(*calls), reply(text: 'Уже готово'), text: text)
      assert_equal 'Запрос отклонён до запуска. Новых задач не создано.', result
      assert_empty dispatched
      assert_empty BackgroundTask.all
    end
  end

  def test_invalid_series_feedback_allows_a_complete_retry
    text = 'Сделай серию комиксов'
    origin(text)
    bad = proposal('generate_image', { series: text, prompt: 'Страница 1' })
    answer(discover('generate_image'), reply(bad, *comic_calls(2)), reply(*comic_calls(3)), reply(text: 'ok'), text: text)
    failure = JSON.parse(@requests[2][:messages][-3][:content])
    assert_equal ['series'], failure['invalid_fields']
    assert_includes failure['hint'], 'routing.series'
    assert_equal 3, dispatched['generate_image']
    assert_equal 3, BackgroundTask.count
  end

  def test_distinct_quoted_jobs_run_in_order_and_recheck_quota
    origin
    parts = %w[рыжего кота]
    calls = parts.map do |part|
      proposal('generate_image', { prompt: part, routing: { deliverables: parts, deliverable: part } })
    end
    RateLimiter.stub(:exceeded?, ->(*) { BackgroundTask.exists? }) do
      RateLimiter.stub(:minutes_until_free, 2) do
        answer(discover('generate_image'), reply(*calls), reply(text: 'ok'))
      end
    end
    first, second = BackgroundTask.order(:id)
    assert_nil first.run_at
    assert second.run_at
    assert_equal 2, BackgroundTask.count
  end

  def test_partial_series_reports_rejection_and_cannot_replay_into_a_different_slot
    text = 'Сделай серию комиксов'
    origin(text)
    options = { text: text, telegram_job_status: { thread_id: nil } }
    calls = comic_calls(2)
    calls[1] = proposal('generate_image', { prompt: 'Страница 2', reference_ids: ['ref-99'],
      routing: { series: 'серию комиксов' } })
    output = answer(discover('generate_image'), reply(*calls), reply(text: 'Готово'), **options)
    assert_equal 'Задание №2 отклонено до запуска.', output
    assert_equal 'Страница 1', BackgroundTask.sole.params_hash['prompt']
    answer(discover('generate_image'), reply(*comic_calls(2).reverse), reply(text: 'ok'), **options)
    assert_equal 1, BackgroundTask.count
    output = answer(discover('generate_image'), reply(*calls), reply(*comic_calls(2)), reply(text: 'ok'), **options)
    assert_empty output
    assert_equal ['Страница 1', 'Страница 2'], BackgroundTask.order(:id).map { |j| j.params_hash['prompt'] }
  end

  def test_reads_cannot_supply_a_dependency_in_the_same_batch_and_web_history_is_logged
    origin
    answer(discover('google_search', 'generate_image'),
      reply(proposal('google_search', { query: 'cat', media_type: 'text' }), proposal('generate_image', { prompt: 'cat' })),
      reply(text: 'Готово'))
    assert_empty dispatched
    assert_equal 2, @engine.last_turn_metrics[:denied]['finish_reads_before_actions']
    assert @requests.last.dig(:options, :debug_dump)
    assert_empty BackgroundTask.all
  end

  def test_private_read_taints_later_search_and_page_requires_actual_source
    answer(discover('load_messages', 'google_search', 'fetch_page'),
      reply(proposal('fetch_page', { url: 'https://example.org/private' })),
      reply(proposal('load_messages', { anchor_id: 100 })),
      reply(proposal('google_search', { query: 'private', media_type: 'text' })), reply(text: 'ok'))
    assert_equal({ 'load_messages' => 1 }, dispatched)
    assert_equal 2, @engine.last_turn_metrics[:denied]['denied']
    denied = JSON.parse(@requests[2][:messages].last[:content])
    assert_equal false, denied['sent']
    assert_equal 'denied', denied['status']
    assert_includes denied['hint'], 'Запрос не отправлен'
  end

  def test_linked_long_posts_survive_serial_and_parallel_reads_without_cutting_json
    text = 'я' * 24_999 + '!'
    first = 'https://x.com/u/status/123'
    second = 'https://example.org/article'
    reader = Object.new
    reader.define_singleton_method(:read_page) { |*, **| WebSearch::Page.new(:ok, :fxtwitter, text, nil) }
    WebSearch::PublicFetch.stub(:new, reader) do
      call = ->(url) { proposal('fetch_page', { url: url }) }
      answer(discover('fetch_page'), reply(call.call(first)), reply(call.call(first), call.call(second)),
        reply(text: 'ok'), text: "Сравни #{first}?s=46&t=token и #{second}")
    end
    assert_equal 3, dispatched['fetch_page']
    assert_equal "#{first}?s=46&t=token", JSON.parse(@requests[2][:messages].last[:content])['url']
    assert_equal "#{first}?s=46&t=token", JSON.parse(@requests[3][:messages][-2][:content])['url']
    [@requests[2][:messages].last, *@requests[3][:messages].last(2)].each do |row|
      assert_equal text, JSON.parse(row[:content])['page_text']
    end
  end

  def test_scope_and_revocation
    origin
    draw = [discover('generate_image'), reply(proposal('generate_image', { prompt: 'кот' })), reply(text: 'no')]
    [{ requester_uid: nil }, { forwarded: true }, { user_initiated: false }, { excluded_tools: ['generate_image'] }].each do |options|
      answer(*draw, **options)
      assert_empty dispatched
    end
    @chat.update!(authorized: false)
    answer(*draw)
    assert_empty dispatched
    assert_empty BackgroundTask.all
  end

  def mixed_routing(job: 'Нарисуй кота', request: 'напиши стих', text: 'Рыжий кот идёт домой.')
    { also_reply: true, text_reply: { job_request: job, text_request: request, text: text } }
  end

  def test_shared_job_and_requested_poem_have_separate_deliveries
    text = 'Нарисуй кота и напиши стих'
    origin(text)
    poem = "Доставлено письмо коту,\nА кот сидит на крыше."
    call = proposal('generate_image', { prompt: 'cat', routing: mixed_routing(text: poem) })
    result = answer(discover('generate_image'), reply(call, text: 'Всё готово!'), reply(text: 'Sent.'),
      text: text, telegram_job_status: { thread_id: nil })
    assert_equal poem, result
    assert_equal 'mixed', @engine.last_turn_metrics[:status]
    job = TelegramJobStatus.for_request(CHAT, 100).jobs.sole
    assert_equal 'pending', job.status
    assert_equal 'cat', job.params_hash['prompt']
    refute_includes job.params_hash.to_json, poem
    assert_equal 1, dispatched['generate_image']
  end

  def test_correcting_invalid_media_routing_preserves_the_original_independent_answer
    text = 'Нарисуй кота и напиши стих'
    origin(text)
    routing = mixed_routing.merge(deliverables: ['Нарисуй кота', 'напиши стих'], deliverable: 'Нарисуй кота')
    image = ->(fields) { reply(proposal('generate_image', { prompt: 'cat', routing: fields })) }
    output = answer(discover('generate_image'), image.call(routing.merge(source: 100)), image.call(routing),
      image.call({}), reply(text: 'Доставлено!'), text: text, telegram_job_status: { thread_id: nil })
    assert_equal 'Рыжий кот идёт домой.', output
    assert_equal 1, @engine.last_turn_metrics[:denied]['invalid_routing']
    assert_equal 1, @engine.last_turn_metrics[:denied]['exclude_text_reply_from_media_deliverables']
    assert_equal 1, dispatched['generate_image']
    assert_empty BackgroundTask.sole.params_hash['harness_outputs']
  end

  def test_mixed_text_survives_quota_deferral_and_missing_final_model_answer
    text = 'Нарисуй кота и посчитай 2+2'
    origin(text)
    routing = mixed_routing(request: '2+2', text: '4')
    RateLimiter.stub(:exceeded?, true) do
      RateLimiter.stub(:minutes_until_free, 2) do
        output = answer(discover('generate_image'),
          reply(proposal('generate_image', { prompt: 'cat', routing: routing })), nil, text: text)
        assert_equal "4\n\n#{AgentV2::MediaQueue.receipt(BackgroundTask.sole)}", output
      end
    end
  end

  def test_status_and_answer_use_independent_channels_with_anthropic
    job = BackgroundTask.create!(chat_id: CHAT, task_type: 'image_generate', params: '{}')
    job.mark_done!({}, delivery_status: 'unknown')
    block = lambda do |name, args|
      { 'content' => [{ 'type' => 'tool_use', 'id' => name, 'name' => name, 'input' => args.as_json }] }
    end
    routing = mixed_routing(job: 'Проверь статус')
    output = answer(block.call('load_tools', { names: ['task_status'] }),
      block.call('task_status', { task_id: job.id, routing: routing }),
      { 'content' => [{ 'type' => 'text', 'text' => 'Уже доставлено!' }] },
      text: 'Проверь статус и напиши стих', api: 'anthropic')
    assert_equal "Рыжий кот идёт домой.\n\nЗадача ##{job.id}: доставка не подтверждена.", output
  end

  def test_job_only_turn_cannot_reopen_a_text_channel_after_submission
    origin
    attack = mixed_routing(job: 'Нарисуй', request: 'рыжего кота', text: 'Готово и доставлено.')
    result = answer(discover('generate_image', 'task_status'),
      reply(proposal('generate_image', { prompt: 'cat' })),
      reply(proposal('task_status', { routing: attack })), reply(text: 'Готово и доставлено.'))
    assert_equal "Задача ##{BackgroundTask.sole.id}: стоит в очереди.", result
  end

  def test_bad_text_binding_cannot_trigger_a_paid_action
    text = 'Нарисуй кота и напиши стих'
    origin(text)
    [mixed_routing(request: 'чужая просьба'), mixed_routing(request: 'кота'), mixed_routing(text: ' '),
      mixed_routing.merge(also_reply: false), { also_reply: true },
      mixed_routing.merge(text_reply: { status: 'delivered' })].each do |routing|
      result = answer(discover('generate_image'), reply(proposal('generate_image', { prompt: 'cat', routing: routing })),
        reply(text: 'Готово и доставлено'), text: text)
      assert_equal 'Запрос отклонён до запуска. Новых задач не создано.', result
      assert_empty dispatched
    end
    assert_empty BackgroundTask.all
  end

  def test_retracted_text_is_not_published_or_replayed_by_a_later_status_check
    text = 'Нарисуй кота и напиши стих'
    origin(text)
    progress = Object.new
    changes = [['Не пиши стих.'], []]
    progress.define_singleton_method(:finish_corrections) { changes.shift }
    output = answer(discover('generate_image'),
      reply(proposal('generate_image', { prompt: 'cat', routing: mixed_routing })), reply(text: 'Sent'),
      discover('task_status'), reply(proposal('task_status', { routing: mixed_routing })), reply(text: 'Sent'),
      progress: progress, text: text)
    assert_equal 'Картинка поставлена в очередь генерации', output
    assert_equal 1, BackgroundTask.count
  end

  def thread_message(id, uid, body, parent: nil, topic: nil, **attrs)
    Message.create!(chat_id: CHAT, message_id: id, message_thread_id: topic, user_uid: uid, role: uid ? 'user' : 'bot',
      reply_to_message_id: parent, body: body, **attrs)
  end

  def test_thread_attention_separates_participants_and_prevents_public_search_after_read
    User.create!(uid: 8, role: 'member', name: 'nick')
    thread_message(10, 7, 'Синий кит')
    thread_message(11, 8, 'Красный мак')
    thread_message(12, nil, 'Балтика', parent: 10)
    thread_message(13, 8, 'Другой вопрос', parent: 12)
    thread_message(15, 7, 'Новый вопрос')
    thread_message(16, 7, 'Уточни', parent: 12)
    thread_message(17, 8, 'SECRET', topic: 4)
    thread_message(18, 8, 'FORWARD', forwarded: true)
    thread_message(101, 8, 'FUTURE')
    thread_message(102, nil, 'Ответ на прошлый вопрос', parent: 11)
    thread_message(103, nil, 'FUTURE ANSWER', parent: 101)
    answer(discover('load_threads', 'google_search'),
      reply(proposal('load_threads', {})), reply(proposal('load_threads', { scope: 'topic' })),
      reply(proposal('google_search', { query: 'Балтика', media_type: 'text' })), reply(text: 'Кит'),
      forum_chat: true, text: 'Чем отличались наши вопросы?')
    assert_equal({ 'load_threads' => 2 }, dispatched)
    assert_equal 1, @engine.last_turn_metrics[:denied]['denied']
    refute_includes @requests.first[:messages].to_json, 'Синий кит'
    mine, topic = @requests.values_at(2, 3).map { |request| JSON.parse(request[:messages].last[:content]) }
    assert_equal [7, 7], mine.map { |branch| branch['owner_uid'] }
    assert_equal [10, 12, 16], mine.find { |b| b['root_id'] == 10 }['messages'].map { |m| m['id'] }
    assert_equal [10, 11, 15, 13], topic.map { |branch| branch['root_id'] }
    assert_equal 'nick', topic[1]['username']
    assert_equal [11, 102], topic[1]['messages'].map { |row| row['id'] }
    assert_equal 12, topic.last['messages'].first['reply_to']
    %w[SECRET FORWARD FUTURE].each { |value| refute_includes topic.to_json, value }
  end

  def test_threads_are_bounded_and_do_not_starve_a_quieter_user
    thread_message(10, 7, 'old')
    thread_message(11, 8, 'other')
    12.upto(31) { |id| thread_message(id, 9, 'a' * 900) }
    topic = AgentV2::Threads.load({ chat_id: CHAT, message_id: 100, user: @user }, 'topic')
    assert_equal 6, topic.size
    assert_equal [7, 9, 8], topic.first(3).map { |branch| branch[:owner_uid] }
    preview = topic[1][:messages].first
    assert_equal 240, preview[:msg].size
    assert preview[:truncated]
  end

  def test_untrusted_or_history_excluded_turn_cannot_fetch_threads
    [{ forwarded: true }, { requester_uid: nil }, { user_initiated: false }, { excluded_tools: ['load_messages'] }].each do |opts|
      answer(discover('load_threads'), reply(proposal('load_threads', { scope: 'topic' })), reply(text: 'no'), **opts)
      assert_empty dispatched
    end
  end

  def test_shared_job_card_owns_reply_even_if_model_claims_delivery
    Settings.chat_gpt['harness_personality'] = 'Язвительно шути.'
    origin
    answer_text = answer(discover('generate_image'),
      reply(proposal('generate_image', { prompt: 'red cat' })),
      reply(text: 'I sent the finished painting.'), telegram_job_status: { thread_id: nil })
    assert_equal '', answer_text
    assert @requests.all? { |request| request.dig(:options, :system_prompt).include?('Язвительно шути.') }
    assert_equal 'receipt', @engine.last_turn_metrics[:status]
    status = TelegramJobStatus.for_request(CHAT, 100)
    assert_equal BackgroundTask.sole.id, status.jobs.sole.id
    assert_equal 'pending', status.jobs.sole.status
  end

  def test_reply_to_status_card_uses_scoped_jobs_without_a_model_lookup
    status = TelegramJobStatus.prepare(CHAT, 90, 8)
    status.update!(message_id: 91)
    job = status.jobs.create!(chat_id: CHAT, task_type: 'image_generate', params: '{}')
    options = { reply_to_message_id: 91, forum_chat: true, forum_thread_id: 8 }
    assert_equal "Задача ##{job.id}: стоит в очереди.", answer(reply(text: 'Ready!'), **options)
    assert_equal 'Unrelated', answer(reply(text: 'Unrelated'), **options, forum_thread_id: 9)
  end

  def test_unmanaged_receipt_survives_false_claim_and_follow_up_correction
    origin
    progress = Object.new
    changes = [['Уточнение'], []]
    progress.define_singleton_method(:finish_corrections) { changes.shift }
    result = answer(discover('generate_image'), reply(proposal('generate_image', { prompt: 'red cat' })),
      reply(text: 'Готово'), reply(text: 'Delivered'), progress: progress)
    assert_equal 'Картинка поставлена в очередь генерации', result
    assert_equal 1, BackgroundTask.count
    assert_equal 1, @engine.last_turn_metrics[:corrections]
  end

  def test_task_status_uses_delivery_evidence_for_single_and_multiple_jobs
    task = BackgroundTask.create!(chat_id: CHAT, task_type: 'image_generate', params: '{}')
    lookup = lambda do |args|
      answer(discover('task_status'), reply(proposal('task_status', args)), reply(text: 'Готово!'),
        progress: TelegramReplyProgress.new(api: nil, chat_id: CHAT, message_id: 100, thread_id: nil))
    end
    assert_equal "Задача ##{task.id}: стоит в очереди.", lookup.call(task_id: task.id)
    task.mark_done!({}, delivery_status: 'unknown')
    assert_equal "Задача ##{task.id}: доставка не подтверждена.", lookup.call(task_id: task.id)
    task.update!(delivery_status: 'failed')
    assert_equal "Задача ##{task.id}: доставка не удалась.", lookup.call(task_id: task.id)
    task.update!(delivery_status: 'delivered')
    assert_equal "Задача ##{task.id}: завершена и доставлена.", lookup.call(task_id: task.id)
    other = BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', params: '{}')
    assert_equal "Задача ##{other.id}: стоит в очереди.\n\nЗадача ##{task.id}: завершена и доставлена.", lookup.call({})
    assert_equal 'Задачу #999999 в этом чате не нашёл.', lookup.call(task_id: 999999)
  end

  def test_latest_receipt_per_job_excludes_shared_card_from_status_list
    origin
    other = BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', params: '{}')
    result = answer(discover('generate_image', 'task_status'),
      reply(proposal('generate_image', { prompt: 'kitten' })), reply(proposal('task_status', {})),
      lambda {
        other.mark_done!({}, delivery_status: 'delivered')
        reply(proposal('task_status', { task_id: other.id }))
      }, reply(text: 'Both are ready.'), telegram_job_status: { thread_id: nil })
    assert_equal "Задача ##{other.id}: завершена и доставлена.", result
  end

  def test_admin_task_inspection_preserves_unconfirmed_status
    @user.update!(role: 'admin')
    job = BackgroundTask.create!(chat_id: CHAT, task_type: 'image_generate', params: '{}')
    job.mark_done!({}, delivery_status: 'unknown')
    result = answer(discover('inspect_bot_state'), reply(proposal('inspect_bot_state', { task_id: job.id })),
      reply(text: 'Delivered.'))
    assert_equal "Задача ##{job.id}: доставка не подтверждена.", result
  end

  def test_failed_or_uncertain_paid_tool_cannot_announce_success
    origin
    tool = Agent::ToolRegistry.find('generate_image')
    attempt = -> { answer(discover(tool.name), reply(proposal(tool.name, { prompt: 'kitten' })), reply(text: 'Delivered')) }
    refusal = Agent::ToolResult.action(status: :failed, action: tool.name, user_text: 'Нужен исходник.')
    tool.stub(:handler, -> { ->(*) { refusal } }) { assert_equal 'Нужен исходник.', attempt.call }
    handler = tool.handler
    interrupted = ->(args, ctx) { handler.call(args, ctx); raise 'lost response' }
    tool.stub(:handler, -> { interrupted }) { assert_includes attempt.call, 'Не удалось подтвердить запуск' }
    assert_equal 1, BackgroundTask.count
  end

  def test_missing_audio_requests_the_file_without_claiming_submission
    origin
    run_cover = lambda do |private_chat|
      answer(discover('cover_audio'), reply(proposal('cover_audio', cover_args)), reply(text: 'Ready!'),
        private_chat: private_chat)
    end
    assert_includes run_cover.call(false), 'Прикрепи аудиофайл'
    assert_includes run_cover.call(true), 'Пришли аудиофайл следующим сообщением'
    assert_empty BackgroundTask.all
  ensure
    PendingAudioRequest.clear(CHAT, @user.uid)
  end

  def test_paid_dedup_at_quota_with_original_prompt_and_no_last_turn
    origin
    RateLimiter.stub(:exceeded?, true) do
      RateLimiter.stub(:minutes_until_free, 2) do
        2.times do
          result = answer(discover('generate_image'),
            *2.times.map { reply(proposal('generate_image', { prompt: 'red cat in amber light' })) }, nil)
          assert_includes result, 'через 2 мин'
          assert_equal 1, dispatched['generate_image']
        end
      end
    end
    job = BackgroundTask.sole
    assert_equal 'image_generate', job.task_type
    assert_equal 'harness', job.params_hash.dig('paid_retry', 'engine')
    assert_in_delta 120, job.run_at - Time.now, 2
    job.update!(run_at: Time.now - 1)
    assert AgentV2::MediaQueue.admit(job)
    refute AgentV2::MediaQueue.admit(job)
  end

  def test_timer_scope_and_gif_denial
    text = 'напомни через минуту'
    origin(text)
    result = answer(discover('schedule_wakeup'),
      reply(proposal('schedule_wakeup', { delay_seconds: 60, reason: 'note' })), reply(text: 'Отдельный ответ'), text: text)
    assert_includes result, 'Отдельный ответ'
    assert_includes result, 'Таймер установлен'
    timer = BackgroundTask.sole
    options = AgentV2::Wakeup.authorized_request(timer)
    assert_equal text, options[:text]
    answer(discover('google_search'), reply(proposal('google_search', { media_type: 'gif', query: 'gif' })),
      reply(text: 'ok'), wakeup: timer)
    assert_empty dispatched
    @chat.update!(agent_engine: 'legacy')
    refute AgentV2::Wakeup.authorized_request(timer)
  end

  def test_correction_discards_pending_call_and_allows_scoped_reads
    progress = Object.new
    pending = false
    progress.define_singleton_method(:correction_pending?) { pending }
    progress.define_singleton_method(:finish_corrections) do
      next [] unless pending
      pending = false
      ['Не ищи. Просто скажи «привет».']
    end
    assert_equal 'Привет', answer(-> { pending = true; discover('google_search') }, reply(text: 'Привет'),
      text: 'Проверь новости о Марсе', progress: progress)
    assert_empty dispatched
    assert_equal 1, @engine.last_turn_metrics[:corrections]
  end

  def test_invalid_args_can_be_corrected_but_the_output_partition_is_stable
    origin
    variants = { deliverables: %w[рыжего кота], deliverable: 'рыжего' }
    image = ->(args) { reply(proposal('generate_image', args)) }
    answer(discover('generate_image'), image.call(prompt: ''), image.call(prompt: 'amber cat'),
      image.call(prompt: 'another cat', routing: variants), reply(text: 'ok'))
    assert_equal 'amber cat', BackgroundTask.sole.params_hash['prompt']
    assert_equal 2, dispatched['generate_image']
    assert_equal 1, @engine.last_turn_metrics[:denied]['output_conflict']

    answer(discover('generate_image'), image.call(prompt: 'duplicate', routing: variants), reply(text: 'ok'))
    assert_equal 1, @engine.last_turn_metrics[:denied]['queue_rejected']
    assert_equal 1, BackgroundTask.count
  end

  def test_multiple_outputs_cannot_be_merged_to_drop_a_prerequisite
    origin
    parts = { deliverables: %w[рыжего кота], deliverable: 'рыжего', prerequisite: 'web' }
    answer(discover('generate_image'), reply(proposal('generate_image', { prompt: 'cat', routing: parts })),
      reply(proposal('generate_image', { prompt: 'cat' })), reply(text: 'no'))
    assert_equal 1, @engine.last_turn_metrics[:denied]['missing_dependency_or_source']
    assert_equal 1, @engine.last_turn_metrics[:denied]['output_conflict']
    assert_empty BackgroundTask.all
  end

  def test_source_controls_and_scoped_catalog
    origin
    answer(discover('cover_audio'), reply(proposal('cover_audio', cover_args.merge(upload_url: 'https://example.org/private'))),
      reply(text: 'no'), forum_chat: true)
    assert_empty dispatched
    names = @requests.first[:tools].first.dig(:function, :parameters, :properties, 'names', :items, :enum)
    assert_empty names & %w[inspect_bot_state get_random_phrase knowledge_search remember]
    assert_includes names, 'load_messages'
    assert_empty BackgroundTask.all
  end

  def cover_args
    { style: 'brass', title: 'horns', instrumental: true, upload_url: '', lyrics: '',
      negative_tags: '', topic: '', with_cover_art: false }
  end

  def test_cover_confirmation_preserves_text_without_authorizing_the_edit
    Message.create!(chat_id: CHAT, message_id: 80, role: 'bot', body: 'take 2', bg_task_external_id: 'take')
    BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'done',
      external_id: 'take', params: { user_uid: 7, upload_file_id: 'file', title: 'Title' }.to_json)
    text = 'Добавь трубы и напиши стих'
    origin(text).update!(reply_to_message_id: 80)
    routing = mixed_routing(job: 'Добавь трубы')
    result = answer(discover('cover_audio'), reply(proposal('cover_audio', cover_args.merge(routing: routing))),
      reply(text: 'Уже готово'), text: text, reply_to_message_id: 80)
    assert_includes result, 'Рыжий кот идёт домой.'
    assert_includes result, 'бот /cover 100'
    assert_empty BackgroundTask.pending
  end

  def test_cover_revision_uses_verified_user_control_and_preserves_original_take
    Message.create!(chat_id: CHAT, message_id: 80, role: 'bot', body: 'take 2',
      bg_task_external_id: 'take', message_thread_id: 55)
    BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'done',
      external_id: 'take', params: { user_uid: 7, upload_file_id: 'original-telegram-id', style: 'old',
        cover_requirements: ['Keep tempo'], instrumental: true, title: 'Title' }.to_json)
    feedback = origin('Add brass')
    feedback.update!(reply_to_message_id: 80)
    request = -> { [discover('cover_audio'), reply(proposal('cover_audio', cover_args)), nil] }
    result = answer(*request.call, text: feedback.body, reply_to_message_id: 80)
    assert_includes result, 'бот /cover 100'
    assert_equal 1, BackgroundTask.count
    confirm = 'бот /cover 100'
    Message.create!(chat_id: CHAT, message_id: 101, user_uid: 7, role: 'user', body: confirm)
    answer(discover('generate_image'), reply(proposal('generate_image', { prompt: 'wrong' })), nil,
      text: '/cover 100', original_request_text: confirm, message_id: 101)
    assert_empty dispatched
    RateLimiter.stub(:exceeded?, true) do
      RateLimiter.stub(:minutes_until_free, 2) do
        answer(*request.call, text: '/cover 100', original_request_text: confirm, message_id: 101)
      end
    end
    assert_equal 1, dispatched['cover_audio']
    job = BackgroundTask.where(status: 'pending').sole
    assert_equal 'original-telegram-id', job.params_hash['upload_file_id']
    assert_equal ['Keep tempo', 'Add brass'], job.params_hash['cover_requirements']
    assert_equal 'brass', job.params_hash['style']
    assert job.run_at
    feedback.update!(edited_at: Time.now)
    job.update!(run_at: Time.now - 1)
    refute AgentV2::MediaQueue.admit(job)
    assert_equal 'cancelled', job.reload.status
    assert_includes answer(text: '/cover 100', original_request_text: confirm, message_id: 101), 'Не удалось подтвердить'
    assert_empty dispatched
  end

  def test_conflicting_explicit_rule_target_is_not_rewritten
    origin
    tool = Agent::ToolRegistry.find('repeal_rule')
    resolver = ->(args, _) { args.merge('id' => 'r-002') }
    tool.stub(:resolve_target, -> { resolver }) do
      answer(discover('repeal_rule'), reply(proposal('repeal_rule', { id: 'r-001' })), reply(text: 'no'))
    end
    assert_empty dispatched
    assert_equal 1, @engine.last_turn_metrics[:denied]['target_conflict']
  end

  def test_discovery_can_materialize_every_authorized_schema
    answer(reply(text: 'ok'), radio: Object.new)
    names = @requests.first[:tools].first.dig(:function, :parameters, :properties, 'names', :items, :enum)
    answer(discover(*names), reply(text: 'ok'), radio: Object.new)
    tools = @requests.last[:tools]
    assert_equal names.sort, tools.map { |d| AgentV2::Tools.tool_name(d) }.sort
    tools.each do |definition|
      tool = Agent::ToolRegistry.find(AgentV2::Tools.tool_name(definition))
      next unless tool
      required = Agent::ToolRegistry.definition_for(tool, api_type: 'openai').dig(:function, :parameters, :required)
      assert_equal required, definition.dig(:function, :parameters, :required)
    end
  end
end
