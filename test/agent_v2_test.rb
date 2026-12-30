require_relative 'test_helper'
require 'ostruct'
require 'telegram/bot'
require_relative '../lib/settings'
require_relative '../lib/gpt_master'
require_relative '../lib/command_context'
require_relative '../lib/command_result'
require_relative '../lib/commands/base'
require_relative '../lib/commands/gpt_helpers'
require_relative '../lib/commands/gpt_chat'
require_relative '../lib/agent/runner'
require_relative '../lib/agent_v2'
require_relative '../lib/knowledge_base'
require_relative '../lib/rate_limiter'
require_relative '../lib/task_runner'
require_relative '../lib/task_handlers/agent_wakeup_handler'
Dir[File.expand_path('../lib/agent/tools/*.rb', __dir__)].sort.each { |file| require file }

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

class AgentV2Test < BotTest
  CHAT = -901

  def setup
    super
    Settings.instance_variable_set(:@_settings, OpenStruct.new(
      chat_gpt: { 'context_messages_size' => 10, 'agent_prompt' => '{USER} | {REQUEST} | {CONTEXT} | {KNOWLEDGE}' },
      telegram: { 'token' => '42:fake' }, knowledge: {}, auth: { 'rate_limits' => {} },
      image_gen: { 'models' => { 'wan-2.7' => { 'edit' => 'fake/wan-edit' } } }
    ))
    @chat = Chat.create!(chat_id: CHAT, agent_engine: 'v2')
    @user = User.create!(uid: 7, name: 'kat', role: 'member')
    @requests = []
  end

  def command(text, topic: nil, sender: 7, radio: nil, forum: !topic.nil?)
    message = OpenStruct.new(text: text, message_id: 100, message_thread_id: topic, photo: [],
      from: OpenStruct.new(id: sender, is_bot: false), chat: OpenStruct.new(id: CHAT, type: 'private', is_forum: forum))
    ctx = CommandContext.new(chat_id: CHAT, message: message, user: @user, radio: radio, cmd: text.downcase)
    Commands::GptChat.new(ctx)
  end

  SUPPORTED = '{"ready":true,"citation_ids":[1]}'.freeze

  def scripted(*responses, api: 'openai', verification: '{"ready":false}')
    factory = lambda do |messages, **options|
      instance = Object.new
      calls = @requests
      instance.define_singleton_method(:call_raw) do |tools:, **|
        calls << { messages: messages.dup, tools: tools, options: options }
        raise 'Unexpected provider request' if responses.empty?
        raw = responses.shift
        raw.respond_to?(:call) ? raw.call : raw
      end
      instance.define_singleton_method(:call) { call_raw(tools: []) }
      instance.define_singleton_method(:call_with_outcome) do
        if options[:purpose] == 'web_verification'
          calls << { messages: messages.dup, tools: [], options: options }
          verdict = verification.respond_to?(:call) ? verification.call(JSON.parse(messages.first[:content])) : verification
          GptMaster::CallOutcome.new(status: :ok, text: verdict)
        else
          GptMaster::CallOutcome.new(status: :ok, text: call_raw(tools: []))
        end
      end
      instance
    end
    GptMaster.stub(:resolve_setting, { api_type: api }) do
      GptMaster.stub(:new, factory) { yield }
    end
  end

  def call(name, args = {}, id: 'a')
    { 'id' => id, 'type' => 'function', 'function' => { 'name' => name, 'arguments' => args.to_json } }
  end

  def openai(*calls, text: nil)
    { 'choices' => [{ 'message' => { 'role' => 'assistant', 'content' => text, 'tool_calls' => calls },
                      'finish_reason' => calls.empty? ? 'stop' : 'tool_calls' }] }
  end

  def select_tools(*names, id: 'select', api: 'openai')
    return openai(call('load_tools', { names: names }, id: id)) if api == 'openai'

    { 'content' => [{ 'type' => 'tool_use', 'id' => id, 'name' => 'load_tools', 'input' => { 'names' => names } }] }
  end

  def offered(request)
    request[:tools].map { |tool| AgentV2::Tools.tool_name(tool) }
  end

  def discoverable(request)
    loader = request[:tools].find { |t| AgentV2::Tools.tool_name(t) == 'load_tools' }
    return [] unless loader

    (loader[:input_schema] || loader.dig(:function, :parameters)).dig(:properties, 'names', :items, :enum)
  end

  def run_engine(text = 'вопрос', **options)
    @engine = AgentV2::Engine.new(text: text, context: '[]', knowledge: '', chat_id: CHAT, user: @user,
      requester_uid: 7, message_id: 100, radio: nil, **options)
    @engine.run
  end

  def enable_router
    common = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__)).fetch('chat_gpt')
    Settings.chat_gpt.merge!(common.slice('agent_prompt', 'agent_v2_history_chars'))
    Settings.chat_gpt['settings'] = common.fetch('settings').slice('agent_router')
  end

  def test_discovery_delays_dynamic_schema_and_keeps_all_required_fields_on_both_apis
    enable_router
    %w[openai anthropic].each do |api|
      @requests.clear
      resolved = []
      build = Agent::ToolRegistry.method(:definition_for)
      resolve = ->(tool, **opts) { resolved << tool.name; build.call(tool, **opts) }
      finish = api == 'openai' ? openai(text: 'Уточни жанр.') : { 'content' => [{ 'type' => 'text', 'text' => 'Уточни жанр.' }] }
      Agent::ToolRegistry.stub(:definition_for, resolve) do
        scripted('{"routes":["music"],"tools":["radio_remove","generate_image"]}',
                 -> { assert_empty resolved; select_tools('compose_song', api: api) },
                 select_tools('cover_audio', id: 'later', api: api), finish, api: api) do
          run_engine('Как записать песню?')
        end
      end
      assert_equal %w[compose_song cover_audio], resolved
      assert_equal ['load_tools'], offered(@requests[1])
      refute_includes discoverable(@requests[1]), 'radio_remove'
      refute_includes @requests.first[:messages].to_json, 'radio_remove'
      assert_equal %w[compose_song load_tools], offered(@requests[2])
      assert_equal %w[compose_song cover_audio load_tools], offered(@requests[3])
      expected = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: api)
      %w[compose_song cover_audio].each do |name|
        assert_equal expected.find { |t| AgentV2::Tools.tool_name(t) == name },
                     @requests.last[:tools].find { |t| AgentV2::Tools.tool_name(t) == name }
      end
      assert_equal 2, @engine.last_turn_metrics[:discovery_rounds]
      assert_equal 1, @engine.last_turn_metrics[:iterations]
      assert_empty @engine.last_turn_metrics[:dispatched]
      assert_empty BackgroundTask.all
    end
  end

  def test_unauthorized_selection_rejects_the_whole_list_and_unloaded_writes_never_run
    radio = Object.new
    radio.define_singleton_method(:request) { |*| raise Minitest::Assertion, 'unselected radio write' }
    scripted(select_tools('radio_request', 'radio_remove'), openai(call('radio_request', { query: 'Track' })),
             openai(text: 'Не выполнено.')) { run_engine('Закажи трек', radio: radio) }
    assert_equal ['load_tools'], offered(@requests[1])
    assert_equal 'invalid_arguments', JSON.parse(@requests[1][:messages].last[:content])['status']
    assert_equal 'denied', JSON.parse(@requests.last[:messages].last[:content])['status']
    assert_empty @engine.last_turn_metrics[:dispatched]
  end

  def test_mixed_selection_and_action_never_dispatch_even_after_discovery_limit
    enable_router
    mixed = ->(i) { openai(call('load_tools', { names: ['calculate'] }, id: "s#{i}"),
                            call('generate_image', { prompt: 'кот' }, id: "img#{i}")) }
    scripted('{"routes":["image"],"tools":["generate_image"]}', *4.times.map(&mixed)) do
      run_engine('Расскажи о картинках.')
    end
    assert_equal 'separate_call_required', JSON.parse(@requests[2][:messages].last[:content])['status']
    assert_equal ['generate_image'], offered(@requests.last)
    assert_empty @engine.last_turn_metrics[:dispatched]
    assert_empty BackgroundTask.all
  end

  def test_denied_status_guess_cannot_disable_the_authoritative_lookup
    enable_router
    scripted('{"routes":["status","chat"],"tools":[]}', openai(call('task_status', { task_id: 42 })),
             openai(text: 'Наверное, готово.'), openai(text: 'Сумма равна 3.')) do
      assert_includes run_engine('Какой статус задачи #42 и сколько будет 1 + 2?'), '#42 в этом чате не нашёл'
    end
    assert_equal 1, @engine.last_turn_metrics[:dispatched]['task_status']
    refute_includes offered(@requests.last), 'task_status'
  end

  def test_chat_can_choose_memory_for_a_community_reference_but_never_in_a_forum
    enable_router
    queries = []
    tool = Agent::ToolRegistry.find('knowledge_search')
    old = tool.handler
    tool.handler = ->(args, _) { queries << args['query']; 'У нас это сиреневый маяк.' }
    scripted('{"routes":["chat"],"tools":[]}', select_tools('knowledge_search'),
             openai(call('knowledge_search', { query: 'Лунопёк' })), openai(text: 'Сиреневый маяк.')) do
      run_engine('Придумай рассказ про Лунопёк')
    end
    assert_equal ['Лунопёк'], queries
    scripted('{"routes":["chat"],"tools":["knowledge_search"]}', openai(text: 'Привет')) do
      run_engine('Привет', forum_chat: true)
    end
    refute_includes discoverable(@requests.last) + offered(@requests.last), 'knowledge_search'
    assert_includes AgentV2::Route.new(%w[chat radio]).tools, 'load_messages'
    refute_includes AgentV2::Route.new(%w[chat web]).tools, 'knowledge_search'
  ensure
    tool.handler = old if tool
  end

  def test_public_question_uses_web_evidence_and_never_chat_memory
    enable_router
    question = 'можно ли выжить после ерофеевских коктейлей типа "слезы комсомолки"?'
    route = { routes: ['web'], tools: ['google_search'] }.to_json
    search = Agent::ToolRegistry.find('google_search')
    old = search.handler
    search.handler = lambda do |args, ctx|
      ctx[:record_text_search].call(args.fetch('query'), [
        { title: 'Слеза комсомолки', link: 'https://example.org/book', snippet: 'В тексте указаны количества.' }
      ])
      'В тексте указаны количества.'
    end
    HindsightMemory.stub(:fact_search?, true) do
      HindsightMemory.stub(:search_facts, ->(*) { flunk 'public question reached the bank' }) do
        scripted(route, openai(call('knowledge_search', { query: question })),
                 openai(call('google_search', { query: 'Ерофеев Слеза комсомолки', media_type: 'text' }, id: 'b')),
                 openai(text: 'В тексте указаны количества.'), verification: SUPPORTED) do
          assert_equal 'В тексте указаны количества.', run_engine(question, context: [{ id: 11, msg: 'PRIVATE' }].to_json)
        end
      end
    end
    refute_includes @requests.to_json, 'PRIVATE'
    assert_equal 'agent_router', @requests.first.dig(:options, :setting)
    refute @requests.first.dig(:options, :debug_dump)
    names = @requests[1][:tools].map { |d| AgentV2::Tools.tool_name(d) }
    assert_includes names, 'google_search'
    assert_empty names & AgentV2::Memory::LOOKUPS
    metrics = @engine.last_turn_metrics
    assert_equal 'web', metrics[:route]
    assert_equal 'model', metrics[:route_source]
    assert_equal 'evidence', metrics[:search_outcome]
    assert_equal 1, metrics[:search_count]
    assert_equal({ 'knowledge_search' => 1, 'google_search' => 1 }, metrics[:attempted])
    assert_equal({ 'google_search' => 1 }, metrics[:dispatched])
  ensure
    search.handler = old if search
  end

  def with_web_source
    tool = Agent::ToolRegistry.find('google_search')
    old = tool.handler
    tool.handler = lambda do |args, ctx|
      ctx[:record_text_search].call(args.fetch('query'), [
        { title: 'Психоанализ', snippet: 'Фрейд описывал фиксацию на анальной стадии.', link: 'https://example.org/stage' }
      ])
      'Фрейд описывал фиксацию на анальной стадии.'
    end
    yield openai(call('google_search', { query: 'Freud anal fixation', media_type: 'text' }))
  ensure
    tool.handler = old
  end

  def test_ordinary_web_checks_retrieved_links_without_another_model_call
    enable_router
    route = '{"routes":["web"],"tools":["google_search"],"web_risk":"ordinary"}'
    answer = 'Фрейд описывал фиксацию. [Источник](https://example.org/stage).'
    with_web_source do |query|
      scripted(route, query, openai(text: answer), verification: ->(*) { flunk 'unexpected verifier' }) do
        assert_equal answer, run_engine('Расскажи о теории Фрейда')
        assert_equal 3, @requests.size
        assert_equal 3, @engine.last_turn_metrics[:llm_calls]
        assert_equal 'evidence', @engine.last_turn_metrics[:search_outcome]
        assert @engine.send(:search_evidence_complete?, draft: 'Фрейд [1](https://example.org/stage)[2](https://example.org/stage)')
        refute @engine.send(:search_evidence_complete?, draft: 'Без источника.')
        refute @engine.send(:search_evidence_complete?, draft: answer.sub('stage', 'stageПРИМЕР'))
        refute @engine.send(:search_evidence_complete?, draft: answer.sub('stage', 'stage!'))
        refute @engine.send(:search_evidence_complete?, draft: "#{answer} https://example.org/stage/other")
        @engine.send(:record_search_discovery, 'Freud', [{ link: 'https://example.org/empty' },
          { link: 'http://127.0.0.1/private', snippet: 'Фрейд' }])
        refute @engine.send(:search_evidence_complete?, draft: 'См. https://example.org/empty')
        refute @engine.send(:search_evidence_complete?, draft: 'См. http://127.0.0.1/private')
        assert @engine.send(:search_evidence_complete?, draft: answer)
      end
    end
  end

  def test_web_risk_requires_explicit_ordinary_and_cannot_downgrade_protected_turns
    enable_router
    answer = 'Фрейд описывал фиксацию. https://example.org/stage'
    with_web_source do |query|
      [['high', ['web'], 'Проверь спорное утверждение о Фрейде'],
       ['unknown', ['web'], 'Расскажи о теории Фрейда'],
       ['ordinary', ['web'], 'Как лечить болезнь по Фрейду?'],
       ['ordinary', %w[web image], 'Расскажи о теории Фрейда и нарисуй иллюстрацию']].each do |risk, domains, question|
        @requests.clear
        route = { routes: domains, tools: ['google_search'], web_risk: risk }.to_json
        scripted(route, query, openai(text: answer), verification: SUPPORTED) do
          assert_includes run_engine(question), answer
        end
        assert_equal 'web_verification', @requests.last[:options][:purpose], question
      end
    end
    assert_empty BackgroundTask.all
  end

  def test_ordinary_continuation_needs_the_complete_question_and_keeps_medical_review
    enable_router
    route = '{"routes":["web"],"tools":["google_search"],"continue_question":true,"web_risk":"ordinary"}'
    answer = 'Фрейд описывал фиксацию. https://example.org/stage'
    with_web_source do |query|
      ['Расскажи о теории Фрейда', 'Как лечить болезнь?', 'История ' * 151 + 'Платить ли налог?'].each_with_index do |question, index|
        @requests.clear
        history = [{ id: 2, role: 'user', msg: question }, { id: 90, role: 'bot', msg: 'Пока не знаю ответа.', reply_to: 2 }]
        scripted(route, query, openai(text: answer), verification: SUPPORTED) do
          assert_equal answer, run_engine('Загугли', context: history.to_json, reply_to_message_id: 90)
        end
        assert_equal question.first(1200), JSON.parse(@requests.first[:messages].first[:content])['previous_question']
        checks = @requests.select { |r| r[:options][:purpose] == 'web_verification' }
        if index.zero?
          assert_empty checks
        else
          assert_equal question, JSON.parse(checks.sole[:messages].first[:content])['request']
        end
      end
    end
  end

  def test_web_continuation_resolves_the_persisted_original_in_command_and_verifier
    enable_router
    question = 'Бот расскажи про застревание на анальной стадии по Фрейду'
    Message.create!(chat_id: CHAT, message_id: 2, message_thread_id: 7, role: 'user', user: @user, body: question)
    Message.create!(chat_id: CHAT, message_id: 90, message_thread_id: 7, role: 'bot', body: 'Пока не знаю ответа.', reply_to_message_id: 2)
    Settings.chat_gpt['context_messages_size'] = 1
    answer = 'Фрейд называл такое застревание фиксацией.'
    route = '{"routes":["web"],"tools":["google_search"],"continue_question":true}'
    with_web_source do |query|
      ['Так загугли, заебал', 'Загугли'].each do |request|
        @requests.clear
        cmd = command(request, topic: 7)
        cmd.send(:message).reply_to_message = OpenStruct.new(message_id: 90, message_thread_id: 7, text: 'Пока не знаю ответа.',
          photo: [], from: OpenStruct.new(id: 42, is_bot: true))
        scripted(route, query, openai(text: answer), verification: SUPPORTED) do
          assert_equal answer, cmd.execute.payload
        end
        assert_equal question, JSON.parse(@requests.first[:messages].first[:content])['previous_question']
        assert_includes @requests[1][:messages].to_json, question
        checks = @requests.select { |r| r[:options][:purpose] == 'web_verification' }
        payload = JSON.parse(checks.sole[:messages].first[:content])
        assert_equal question, payload['request']
        assert_equal answer, payload.dig('arguments', 'answer')
        refute_includes payload.to_json, request
        refute checks.sole[:options][:debug_dump]
      end
    end
    assert_empty BackgroundTask.all
  end

  def test_web_continuation_cannot_export_an_ineligible_parent
    enable_router
    route = '{"routes":["web"],"tools":["google_search"],"continue_question":true}'
    [{ thread: 8 }, { fwd: true }, { msg: 'Какой мой пароль в чате? PRIVATE' }].each do |attributes|
      rows = [{ id: 2, role: 'user', msg: 'PRIVATE', thread: 7 }.merge(attributes),
              { id: 90, role: 'bot', msg: 'Пока не знаю ответа.', reply_to: 2, thread: 7 }]
      scripted(route) do
        assert_equal Agent::Turn::PROOF_CLARIFICATION, run_engine('Так загугли', context: rows.to_json,
          forum_chat: true, forum_thread_id: 7, reply_to_message_id: 90)
      end
      assert_empty @engine.last_turn_metrics[:dispatched]
      refute_includes @requests.to_json, 'PRIVATE'
    end
  end

  def test_web_capable_prompts_exclude_ineligible_ancestors_even_on_router_failure
    enable_router
    rows = [{ id: 2, role: 'user', msg: 'Какой мой пароль в чате? PRIVATE' },
            { id: 90, role: 'bot', msg: 'Пока не знаю ответа.', reply_to: 2 }]
    ['invalid', '{"routes":["web","chat"],"tools":["google_search"]}'].each do |route|
      draft = openai(text: 'Какой вопрос?')
      scripted(route, draft, draft) do
        run_engine('Так загугли', context: rows.to_json, reply_to_message_id: 90)
      end
      refute_includes @requests.to_json, 'PRIVATE'
    end
  end

  def test_semantic_review_uses_the_whole_opened_excerpt_and_preserves_url_parentheses
    url = 'https://example.org/Rock_(music)'
    verify = lambda do |payload|
      span = payload['source_spans'].find { |item| item['quote'].include?('в 2020 году') }
      assert_equal url, span.fetch('source')
      {ready: true, citation_ids: [span['id']]}.to_json
    end
    scripted(verification: verify) do
      engine = AgentV2::Engine.new(text: 'Проверь, когда вышел альбом', context: '[]', knowledge: '',
        chat_id: CHAT, user: @user, radio: nil)
      engine.send(:record_page, url, 'a' * 10_000 + 'Альбом вышел в 2020 году.')
      assert engine.send(:search_evidence_complete?, draft: "В 2020 году [источник](#{url}).")
      refute engine.send(:search_evidence_complete?, draft: "В 2020 году [источник](#{url}/another).")
    end
  end

  def test_semantic_review_keeps_all_subjects_and_rejects_bad_verdicts_even_in_fallback
    enable_router
    request = 'Проверь, когда вышли «Солярис» и «Дюна»? Кто их написал?'
    draft = openai(text: 'Оба вышли вчера.')
    with_web_source do |query|
      ['{"ready":false}', 'malformed', '{"ready":true,"citation_ids":[22]}', nil].each do |verdict|
        @requests.clear
        scripted('invalid', select_tools('google_search'), query, draft, draft, verification: verdict) do
          assert_equal 'Пока не знаю ответа.', run_engine(request)
        end
        checks = @requests.select { |r| r[:options][:purpose] == 'web_verification' }
        assert_equal request, JSON.parse(checks.sole[:messages].first[:content])['request']
      end
      scripted('invalid', select_tools('google_search'), query, draft, draft) do
        assert_equal 'Пока не знаю ответа.', run_engine('Расскажи о застревании по Фрейду')
      end
      assert_equal 'unverified', @engine.last_turn_metrics[:search_outcome]
    end
  end

  def test_semantic_approval_is_specific_to_the_draft_and_retrieved_urls
    enable_router
    request = 'Расскажи про застревание по Фрейду'
    answer = 'В теории Фрейда это фиксация.'
    with_web_source do |query|
      verifier = ->(payload) { payload.dig('arguments', 'answer').start_with?(answer) ? SUPPORTED : '{"ready":false}' }
      scripted('{"routes":["web"],"tools":["google_search"]}', query, openai(text: answer), verification: verifier) do
        assert_equal answer, run_engine(request)
        refute @engine.send(:search_evidence_complete?, draft: 'Другое утверждение.')
        refute @engine.send(:search_evidence_complete?, draft: "#{answer} https://example.org/invented")
      end
    end
  end

  def test_implicit_search_preserves_each_title_and_rejects_an_unrelated_novel
    enable_router
    search = Agent::ToolRegistry.find('google_search')
    old = search.handler
    search.handler = lambda do |args, ctx|
      ctx[:record_text_search].call(args.fetch('query'), [
        { title: 'Вышел роман Дюна', snippet: 'В 1965 году', link: 'https://example.org/dune' }
      ])
      'Дюна вышла в 1965 году.'
    end
    query = openai(call('google_search', { query: 'вышел роман Дюна', media_type: 'text' }))
    draft = openai(text: 'Оба вышли в 1965.')
    ['В каком году вышел роман „Солярис“?', 'В каком году вышел роман Солярис?', 'Когда вышли «Солярис» и «Дюна»?'].each do |q|
      scripted('{"routes":["web"],"tools":["google_search"]}', query, draft, draft) do
        assert_equal 'Пока не знаю ответа.', run_engine(q)
      end
      assert_equal 'unverified', @engine.last_turn_metrics[:search_outcome]
    end
  ensure
    search.handler = old if search
  end

  def test_explicit_research_survives_a_wrong_route_and_uses_the_resolved_claim
    enable_router
    search = Agent::ToolRegistry.find('google_search')
    old = search.handler
    queries = []
    search.handler = lambda do |args, ctx|
      queries << args.fetch('query')
      ctx[:record_text_search].call(queries.last, [
        { title: 'Марс покрыт пылью', link: 'https://example.org/mars' }
      ])
      'Марс покрыт пылью.'
    end
    context = [{ id: 20, role: 'bot', msg: 'Марс покрыт пылью (https://science.nasa.gov/mars/).' }].to_json
    scripted('{"routes":["chat"]}', select_tools('google_search'), openai(call('google_search', { query: 'пруф', media_type: 'text' })),
             openai(text: 'Марс покрыт пылью.'), verification: SUPPORTED) do
      assert_equal 'Марс покрыт пылью.', run_engine('пруфани', context: context, reply_to_message_id: 20)
    end
    assert_equal ['Марс покрыт пылью.'], queries
    assert_equal 'evidence', @engine.last_turn_metrics[:search_outcome]
    scripted('{"routes":["chat"]}', select_tools('google_search'), openai(call('google_search', { query: 'Марс', media_type: 'text' })),
             openai(text: 'Марс покрыт пылью.'), verification: SUPPORTED) { run_engine('погугли Марс') }
    assert_equal 'Марс', queries.last
    assert_equal 1, @engine.last_turn_metrics[:search_count]
  ensure
    search.handler = old if search
  end

  def test_mixed_lookup_verifies_only_the_authorized_public_fragment
    enable_router
    search = Agent::ToolRegistry.find('google_search')
    old = search.handler
    queries = []
    search.handler = lambda do |args, ctx|
      queries << args.fetch('query')
      ctx[:record_text_search].call(queries.last, [
        { title: 'Афиша фестиваля Ледяная Комета', snippet: 'Зал Медная Сфера.', link: 'https://example.org/program' }
      ])
      'Зал Медная Сфера.'
    end
    request = 'Какой талисман мы выбрали для ночного эфира и как называется зал фестиваля «Ледяная Комета»?'
    private_query = { query: 'талисман ночного эфира', media_type: 'text' }
    public_query = private_query.merge(routing: { public_query: 'фестиваля «Ледяная Комета»' })
    scripted('{"routes":["memory","web"],"tools":["google_search"]}', openai(call('google_search', private_query)),
             openai(call('google_search', public_query, id: 'b')), openai(text: 'Зал Медная Сфера.'), verification: SUPPORTED) do
      assert_equal 'Зал Медная Сфера.', run_engine(request)
    end
    assert_equal ['фестиваля «Ледяная Комета»'], queries
    assert_equal 'memory+web', @engine.last_turn_metrics[:route]
    assert_equal 'evidence', @engine.last_turn_metrics[:search_outcome]
    assert_equal 1, @engine.last_turn_metrics[:search_count]
  ensure
    search.handler = old if search
  end

  def test_web_pronoun_matches_the_replied_to_subject
    enable_router
    search = Agent::ToolRegistry.find('google_search')
    old = search.handler
    search.handler = lambda do |args, ctx|
      ctx[:record_text_search].call(args.fetch('query'), [
        { title: 'Лем родился в 1921 году', link: 'https://example.org/lem' }
      ])
      'В 1921.'
    end
    scripted('{"routes":["web"],"tools":["google_search"]}', openai(call('google_search', { query: 'Лем дата рождения', media_type: 'text' })),
             openai(text: 'В 1921.'), verification: SUPPORTED) do
      assert_equal 'В 1921.', run_engine('А когда он родился?', reply_to_message_id: 1,
        context: [{ id: 1, role: 'bot', msg: 'Автор — Станислав Лем.' }].to_json)
    end
    assert_equal 'evidence', @engine.last_turn_metrics[:search_outcome]
  ensure
    search.handler = old if search
  end

  def test_domains_cover_the_registry_and_web_cannot_send_media
    enable_router
    all = Agent::ToolRegistry.tools.map(&:name) - ['cancel_task']
    assert_empty all - AgentV2::Route::TOOLS.values.flatten
    scripted('{"routes":["web"],"tools":["google_search"]}', openai(call('google_search', { query: 'Марс', media_type: 'photo' })),
             openai(text: 'Не знаю.'), openai(text: 'Не знаю.')) { run_engine('Где находится Марс?') }
    assert_empty @engine.last_turn_metrics[:dispatched]
    assert_equal 0, @engine.last_turn_metrics[:search_count]
  end

  def test_implicit_fact_needs_evidence_even_when_model_tries_to_answer_directly
    enable_router
    guess = openai(text: 'Догадка')
    scripted('{"routes":["web"],"tools":["google_search"]}', guess, guess) do
      assert_equal 'Пока не знаю ответа.', run_engine('Где жил Лем?')
    end
    assert_equal 'search_unverified', @engine.last_turn_metrics[:status]
    assert_equal 'unverified', @engine.last_turn_metrics[:search_outcome]
  end

  def test_chat_recovers_omitted_history_only_from_the_current_topic
    enable_router
    Settings.chat_gpt['agent_v2_history_chars'] = 0
    [[97, 7, 'Сиреневый маяк'], [98, 8, 'OTHER TOPIC'], [100, 7, 'Продолжи текст']].each do |id, topic, body|
      Message.create!(chat_id: CHAT, message_id: id, message_thread_id: topic, user: @user, role: 'user', body: body)
    end
    scripted('{"routes":["chat"],"tools":["load_messages"]}', openai(call('load_messages', { anchor_id: 100 })),
             openai(text: 'Сиреневый маяк светил.')) do
      assert_equal 'Сиреневый маяк светил.', command('Продолжи текст', topic: 7).execute.payload
    end
    first = @requests[1]
    refute_includes first[:messages].to_json, 'Сиреневый маяк'
    assert_includes @requests.last[:messages].last[:content], 'Сиреневый маяк'
    refute_includes @requests.to_json, 'OTHER TOPIC'
    tool = first[:tools].find { |t| AgentV2::Tools.tool_name(t) == 'load_messages' }
    assert_equal ['anchor_id'], tool.dig(:function, :parameters, :required)
    assert_empty BackgroundTask.all
  end

  def test_compact_chat_keeps_row_metadata_and_sender_without_unused_instructions
    enable_router
    row = { id: 12, role: 'user', who: { uid: 3, username: 'kate' }, msg: 'TEXT', thread: 7, fwd: true,
            edited: true, reply_to: 10, quote: 'excerpt', reactions: [{ emoji: '👍' }], audio: true,
            audio_meta: { title: 'TRACK', performer: 'Artist', duration: 35, mime: 'audio/mpeg' }, photo: true }
    scripted('{"routes":["chat"]}', openai(text: 'Привет!')) do
      run_engine('Привет', context: [row].to_json, forum_thread_id: 7)
    end
    content = @requests.last[:messages].first[:content]
    assert_includes content, [row].to_json
    ['Привет', 'kat', 'msg id=100', 'who.uid=7', Date.today.iso8601].each { |value| assert_includes content, value }
    refute_match(/upload_url|опциональные поля|Планы и заметки|Сведения чата|photos_only/, content)
    assert_operator content.length - [row].to_json.length, :<, 450
    %w[web page].each { |domain| refute_includes AgentV2::Route.new(['chat', domain]).tools, 'load_messages' }
  end

  def test_music_receives_shared_routing_help_once_and_keeps_nonempty_notes
    enable_router
    Agent::Scratchpad.stub(:render, 'ACTIVE_RULE') do
      scripted('{"routes":["music"],"tools":["compose_song"]}', openai(text: 'Хорошо.')) do
        run_engine('Как записать песню?', knowledge: 'STORED_FACT')
      end
    end
    first = @requests.last
    content = first[:messages].first[:content]
    %w[ACTIVE_RULE STORED_FACT audio_meta.title].each { |value| assert_includes content, value }
    assert_equal 1, first[:options][:system_prompt].scan('lookup_condition').size
    tool = first[:tools].find { |t| AgentV2::Tools.tool_name(t) == 'compose_song' }
    fields = tool.dig(:function, :parameters, :properties, 'routing', :properties)
    assert_equal %w[also_reply deliverable deliverables lookup_condition prerequisite source], fields.keys.sort
    assert_equal %w[none web read mixed], fields['prerequisite'][:enum]
    assert_equal [2, 8], fields['deliverables'].values_at(:minItems, :maxItems)
    refute fields.values.any? { |spec| spec.key?(:description) }
  end

  def test_context_projection_pins_the_reply_and_isolates_the_topic
    enable_router
    rows = [{ id: 1, msg: 'ORIGINAL', thread: 7 }, { id: 2, msg: 'REPLY', quote: 'QUOTE', reply_to: 1, thread: 7 },
            { id: 3, msg: 'OTHER TOPIC', thread: 8 }]
    30.times { |i| rows << { id: i + 4, thread: 7, msg: 'x' * 480 } }
    scripted('{"routes":["chat"]}', openai(text: 'Привет!')) do
      run_engine('Привет', context: rows.to_json, forum_thread_id: 7, reply_to_message_id: 2)
    end
    prompt = @requests.last[:messages].to_json
    %w[ORIGINAL REPLY QUOTE].each { |str| assert_includes prompt, str }
    refute_includes @requests.to_json, 'OTHER TOPIC'
    assert_operator prompt.length, :<, 6500
    assert_operator @engine.last_turn_metrics[:context_chars][:system], :<, 6000
    assert_operator @engine.last_turn_metrics[:schema_chars], :<, 3500
    assert_equal 'chat', @engine.last_turn_metrics[:route]
  end

  def test_router_only_narrows_existing_permissions_and_preserves_no_search
    enable_router
    scripted('{"routes":["web","radio"],"tools":["google_search","radio_search","radio_remove"]}', openai(text: 'Сам отвечу.')) do
      run_engine('Ответь без поиска, что такое радио?')
    end
    names = @requests.last[:tools].map { |d| AgentV2::Tools.tool_name(d) }
    assert_empty names & %w[google_search fetch_page radio_remove]
    assert_includes names, 'radio_search'
    assert_equal 'not_required', @engine.last_turn_metrics[:search_outcome]
  end

  def test_invalid_route_degrades_to_authorized_catalog_and_checks_text_search
    enable_router
    tool = Agent::ToolRegistry.find('google_search')
    old = tool.handler
    tool.handler = ->(*) { 'Ничего не найдено' }
    scripted('{"routes":["invented"]}', select_tools('google_search'), openai(call('google_search', { query: 'проверка', media_type: 'text' })),
             openai(text: 'Не знаю.'), openai(text: 'Не знаю.')) { run_engine('Что скажешь?') }
    assert_equal 1, @engine.last_turn_metrics[:search_count]
    assert_equal 'unverified', @engine.last_turn_metrics[:search_outcome]
    assert_equal 'fallback', @engine.last_turn_metrics[:route_source]
    assert_equal 'web', @engine.last_turn_metrics[:route]
    refute_includes @requests.last[:tools].map { |d| AgentV2::Tools.tool_name(d) }, 'radio_remove'
  ensure
    tool.handler = old if tool
  end

  def test_router_timeout_keeps_discovery_and_scoped_history_budget
    enable_router
    history = [{ id: 1, msg: 'PINNED' }, { id: 2, msg: 'OVERSIZED' * 500 }, { id: 3, msg: 'RECENT' }]
    %w[openai anthropic].each do |api|
      raw = api == 'openai' ? openai(text: 'Привет') : { 'content' => [{ 'type' => 'text', 'text' => 'Привет' }] }
      scripted(-> { raise Timeout::Error }, select_tools('google_search', api: api), raw, api: api) do
        run_engine('Привет', context: history.to_json, reply_to_message_id: 1)
      end
      request = @requests.last
      assert_equal 'fallback', @engine.last_turn_metrics[:route_source]
      assert_includes request[:messages].to_json, 'PINNED'
      assert_includes request[:messages].to_json, 'RECENT'
      refute_includes request[:messages].to_json, 'OVERSIZED'
      full = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: api)
      search = ->(tools) { tools.find { |d| AgentV2::Tools.tool_name(d) == 'google_search' } }
      original = search.call(full)
      selected = search.call(request[:tools])
      assert_equal ['load_tools'], offered(@requests[-2])
      refute_includes discoverable(@requests[-2]), 'radio_remove'
      assert_equal original, selected
      catalog = AgentV2::Tools.new(request[:tools])
      assert_nil catalog.reject_reason('google_search', { 'query' => 'кот', 'media_type' => 'text' })
      assert_equal 'invalid_arguments', catalog.reject_reason('google_search', { 'query' => 'кот', 'media_type' => 'invalid' })
      assert_equal 'denied', catalog.reject_reason('radio_remove', {})
      assert Agent::ToolRouting::SEARCH.fetch('public_query').key?(:description)
    end
  end

  def test_registry_parity_for_both_roles_and_both_providers
    VideoGen.stub(:enabled?, true) do
      HindsightMemory.stub(:available_for_lookup?, true) do
        %w[admin member].product(%w[openai anthropic]).each do |role, api|
          @user.update!(role: role)
          raw = api == 'openai' ? openai(text: 'Привет') : { 'content' => [{ 'type' => 'text', 'text' => 'Привет' }] }
          scripted(raw, api: api) { run_engine('Привет') }
          assert_equal ['load_tools'], offered(@requests.last)
          offered = discoverable(@requests.last)
          expected = Agent::ToolRegistry.tools.reject { |tool| tool.admin_only && role != 'admin' }.map(&:name)
          # Cancellation is native. Skill discovery is specific to V2.
          assert_equal ((expected - ['cancel_task']) + %w[load_skill schedule_wakeup]).sort, offered.sort, [role, api].inspect
        end
      end
    end
  end

  def test_real_command_selects_only_one_engine_and_preserves_reply
    chat = command('Сколько будет 6 на 7?')
    assert chat.match?
    assert_equal Agent::Runner, Agent.engine_for(CHAT - 1)
    scripted(select_tools('calculate'), openai(call('calculate', { operation: 'multiply', operands: [6, 7] })), openai(text: '42')) do
      Agent::Runner.stub(:new, ->(**) { flunk 'legacy ran' }) do
        result = chat.execute
        assert_equal '42', result.payload
        assert_equal 100, result.meta[:reply_to_message_id]
      end
    end
    assert_includes @requests.last[:messages].last[:content], '42'
    assert_equal 7, @requests.first[:options][:user_uid]
    @chat.update!(agent_engine: 'legacy')
    chat.define_singleton_method(:get_relevant_knowledge) { |_| '' }
    legacy = OpenStruct.new(run: 'original', deferred_recall_receipt: nil)
    Agent::Runner.stub(:new, legacy) { assert_equal 'original', chat.execute.payload }
  end

  def test_radio_mutations_require_the_real_sender_and_admin_role
    radio = Object.new
    removed = []
    radio.define_singleton_method(:remove) { |ids| removed << ids }
    proposal = openai(call('radio_remove', { ids: [7] }))
    request = 'Удали трек 7 из очереди.'
    scripted(proposal, openai(text: 'Нет доступа.')) { command(request, radio: radio).execute }
    refute_includes discoverable(@requests[-2]) + offered(@requests[-2]), 'radio_remove'
    @user.update!(role: 'admin')
    scripted(proposal, openai(text: 'Нет доступа.')) { command(request, sender: 99, radio: radio).execute }
    refute_includes discoverable(@requests[-2]) + offered(@requests[-2]), 'radio_remove'
    assert_empty removed
    scripted(select_tools('radio_remove'), proposal, openai(text: 'Готово.')) { command(request, radio: radio).execute }
    assert_equal [[7]], removed
  end

  def test_image_order_uses_real_queue_and_selected_engine_even_if_switched_mid_turn
    proposal = lambda do
      @chat.update!(agent_engine: 'legacy')
      openai(call('generate_image', { prompt: 'рыжий кот' }))
    end
    Agent::Runner.stub(:new, ->(**) { flunk 'legacy ran during a V2 turn' }) do
      scripted(select_tools('generate_image'), proposal, openai(text: 'В очереди.')) do
        command('Нарисуй рыжего кота', topic: 12).execute
      end
    end
    task = BackgroundTask.where(chat_id: CHAT).sole
    assert_equal 'image_generate', task.task_type
    assert_equal [7, 100, 12], task.params_hash.values_at('origin_user_id', 'origin_message_id', 'forum_thread_id')
    assert_equal 'pending', task.status
    assert_equal Agent::Runner, Agent.engine_for(CHAT)
  end

  def test_status_and_injected_writes_never_mutate_radio_or_queue
    radio = Object.new
    radio.define_singleton_method(:request) { |_| raise Minitest::Assertion, 'unexpected radio write' }
    calls = [call('task_status', { task_id: 42 }), call('radio_request', { query: 'Sample' }, id: 'b'),
             call('generate_image', { prompt: 'example' }, id: 'c')]
    scripted(select_tools('task_status'), openai(*calls), openai(text: 'Задача #42 доставлена')) do
      result = command('бот какой статус задачи #42?', radio: radio).execute
      assert_includes result.payload, '#42 в этом чате не нашёл'
    end
    assert_empty BackgroundTask.all
    assert_equal %w[deferred denied denied],
      @requests.last[:messages].last(3).sort_by { |m| m[:tool_call_id] }.map { |m| JSON.parse(m[:content])['status'] }
    refute_includes @requests.first[:tools].map { |t| t[:function][:name] }, 'radio_request'
  end

  def test_denies_fabricated_authority_and_rejects_bad_types
    calls = [call('cancel_task', { task_id: 1 }), call('calculate', { operation: 'divide', operands: ['3', 2] }, id: 'b'),
             call('load_messages', { anchor_id: 1, chat_id: CHAT - 1 }, id: 'c')]
    scripted(select_tools('calculate', 'load_messages'), openai(*calls), openai(text: 'Нужны подробности')) { run_engine }
    assert_equal %w[denied invalid_arguments invalid_arguments],
      @requests.last[:messages].last(3).sort_by { |m| m[:tool_call_id] }.map { |m| JSON.parse(m[:content])['status'] }
  end

  def test_keeps_independent_answer_and_only_the_authorized_status
    reads = [call('task_status', { task_id: 42 }), call('task_status', { task_id: 43 }, id: 'b'),
             call('calculate', { operation: 'add', operands: [1, 2] }, id: 'c')]
    scripted(select_tools('task_status', 'calculate'), openai(*reads), openai(text: 'Сумма равна 3.')) do
      reply = run_engine('Какой статус задачи #42 и сколько будет 1 + 2?')
      assert_equal "Задачу #42 в этом чате не нашёл.\nСумма равна 3.", reply
    end
    assert_equal 'invalid_target', JSON.parse(@requests.last[:messages][-2][:content])['status']
  end

  def test_status_and_other_reads_survive_separate_rounds_in_either_order
    first = openai(call('task_status', { task_id: 42 }))
    second = openai(call('calculate', { operation: 'add', operands: [1, 2] }, id: 'b'))
    [first, second].permutation.each do |rounds|
      scripted(select_tools('task_status', 'calculate'), *rounds, openai(text: 'Сумма равна 3.')) do
        reply = run_engine('Какой статус задачи #42 и сколько будет 1 + 2?')
        assert_equal "Задачу #42 в этом чате не нашёл.\nСумма равна 3.", reply
      end
    end
  end

  def test_real_provider_failure_returns_once_without_a_legacy_event
    Settings.chat_gpt.merge!('settings' => { 'agent' => { 'provider' => 'openai', 'model' => 'test' } },
                             'providers' => { 'openai' => { 'api_type' => 'openai', 'api_key' => 'fake' } })
    HTTParty.stub(:post, OpenStruct.new(code: 503, body: '{}')) do
      Agent::ErrorReporter.stub(:report, ->(**) { flunk 'duplicate event' }) do
        assert_equal AgentV2::Engine::SAFE_FAILURE_REPLY, command('Вопрос', topic: 12).execute.payload
      end
    end
    assert_empty BackgroundTask.all
  end

  def test_correction_discards_pending_call_and_forbids_new_execution
    progress = Object.new
    progress.define_singleton_method(:call) { |*| }
    pending = []
    progress.define_singleton_method(:open_corrections) {}
    progress.define_singleton_method(:correction_pending?) { pending.any? }
    progress.define_singleton_method(:finish_corrections) { pending.shift(pending.length) }
    progress.define_singleton_method(:checkpoint!) {}
    progress.define_singleton_method(:during_provider_request) { |&block| block.call }
    radio = Object.new
    radio.define_singleton_method(:track) { raise Minitest::Assertion, 'stale tool call' }
    initial = -> { pending << 'только текст'; openai(call('radio_current_track')) }
    scripted(initial, openai(call('radio_current_track', {}, id: 'b'))) do
      assert_equal AgentV2::Engine::SAFE_FAILURE_REPLY, run_engine(radio: radio, progress: progress)
    end
    assert_empty @requests.last[:tools]
    assert_includes @requests.last[:messages].last[:content], 'только текст'
    refute_includes @requests.last[:messages].to_json, 'radio_current_track'
  end

  def test_vision_uses_the_configured_setting_and_correct_media
    Settings.chat_gpt['settings'] = { 'agent_vision' => {} }
    image = { data: 'cGl4ZWxz', media_type: 'image/png' }
    scripted(openai(text: 'Описание')) do
      assert_equal 'Описание', run_engine('Что здесь?', image: image)
    end
    assert_equal 'agent_vision', @requests.first[:options][:setting]
    assert_equal image[:data], @requests.first[:messages].first[:content].first[:source][:data]
  end

  def test_malformed_provider_data_and_reused_ids_fail_closed
    [{ 'choices' => [] }, openai(call('x')).tap { |r| r['choices'][0]['finish_reason'] = 'length' }].each do |raw|
      scripted(raw) { assert_equal AgentV2::Engine::SAFE_FAILURE_REPLY, run_engine }
    end
    scripted(openai(call('x')), openai(call('x'))) { assert_equal AgentV2::Engine::SAFE_FAILURE_REPLY, run_engine }
  end

  def test_malformed_batch_never_runs_the_valid_prefix_or_the_old_engine
    bad = call('calculate', {}, id: 'b')
    bad['function']['arguments'] = '{'
    radio = Object.new
    radio.define_singleton_method(:track) { raise Minitest::Assertion, 'executed prefix' }
    Agent::Runner.stub(:new, ->(**) { flunk 'legacy retry' }) do
      [bad, call('calculate'), call('calculate', [], id: 'x')].each do |entry|
        scripted(openai(call('radio_current_track'), entry)) do
          assert_equal AgentV2::Engine::SAFE_FAILURE_REPLY, command('что играет?', radio: radio).execute.payload
        end
      end
    end
  end

  def test_anthropic_batch_is_one_result_turn_and_includes_only_approved_skill_text
    blocks = ['show-announcement-v1', '../private'].each_with_index.map do |skill, i|
      { 'type' => 'tool_use', 'id' => "t#{i}", 'name' => 'load_skill', 'input' => { 'id' => skill } }
    end
    scripted(select_tools('load_skill', api: 'anthropic'), { 'content' => blocks, 'stop_reason' => 'tool_use' },
             { 'content' => [{ 'type' => 'text', 'text' => 'Когда эфир?' }] }, api: 'anthropic') do
      assert_equal 'Когда эфир?', run_engine
    end
    results = @requests.last[:messages].last
    assert_equal 'user', results[:role]
    assert_equal %w[t0 t1], results[:content].map { |b| b[:tool_use_id] }
    assert_includes results[:content].first[:content], 'ведущего'
    assert_includes results[:content].last[:content], 'invalid_arguments'
    refute_includes @requests.first[:tools].to_json, 'ведущего'
  end

  def test_scoped_memory_detects_changed_sources_at_render
    row = Knowledge.create!(chat_id: CHAT, topic: 'передача', content: 'в пятницу', source: 'manual')
    search = ->(query, chat_id:, top_k:, **) { assert_equal [CHAT, 'шоу', 5], [chat_id, query, top_k]; [row] }
    HindsightMemory.stub(:fact_search?, true) do
      HindsightMemory.stub(:search_facts, search) do
        scripted(select_tools('knowledge_search'), openai(call('knowledge_search', { query: 'шоу' })), -> { row.update!(content: 'в субботу'); openai(text: 'в пятницу') }) do
          assert_equal AgentV2::Memory::STALE, command('когда шоу?').execute.payload
        end
      end
    end
    assert_includes @requests.last[:messages].last[:content], 'пятницу'
  end

  def test_forum_general_and_named_topics_never_use_chat_wide_memory
    HindsightMemory.stub(:fact_search?, true) do
      [nil, 8].each do |topic|
        scripted(openai(call('knowledge_search', { query: 'шоу' })), openai(text: 'Не знаю.')) do
          run_engine('шоу', forum_chat: true, forum_thread_id: topic)
        end
        assert_equal 'denied', JSON.parse(@requests.last[:messages].last[:content])['status']
      end
    end
  end

  def test_topic_lookup_preserves_local_only_scope_without_access_to_either_bank
    Knowledge.create!(chat_id: CHAT, topic: 'Мира', content: 'Secret from another topic')
    HindsightMemory.stub(:search_facts, ->(*) { flunk 'bank is chat-wide' }) do
      [true, false].product([nil, 8]).each do |native, topic|
        HindsightMemory.stub(:fact_search?, native) do
          chat = command('бот найди в памяти факты про Миру', topic: topic, forum: true)
          scripted(openai(text: 'Не знаю.')) { chat.execute }
          assert_equal ['load_messages'], discoverable(@requests.last)
          refute_includes @requests.last[:messages].to_json, 'Secret from another topic'
        end
      end
    end
  end

  def test_unverified_sender_cannot_send_media_through_an_external_read
    search = Agent::ToolRegistry.find('google_search')
    handler = search.handler
    search.handler = ->(*) { flunk 'sent media' }
    scripted(openai(call('google_search', { query: 'кот', media_type: 'photo' })), openai(text: 'Нет доступа.')) do
      command('Пришли фото', sender: 99).execute
    end
    refute_includes discoverable(@requests.first) + offered(@requests.first), 'google_search'
    assert_equal 'denied', JSON.parse(@requests.last[:messages].last[:content])['status']
  ensure
    search.handler = handler
  end

  def test_memory_refinement_is_bounded_and_distinguishes_an_outage
    queries = []
    search = ->(query, **) { queries << query; query == 'кто' ? nil : [] }
    HindsightMemory.stub(:fact_search?, true) do
      HindsightMemory.stub(:search_facts, search) do
        requests = %w[кто ведущий когда].map { |q| openai(call('knowledge_search', { query: q }, id: q)) }
        scripted(select_tools('knowledge_search'), *requests, openai(text: 'Не знаю.')) { run_engine }
      end
    end
    assert_equal %w[кто ведущий], queries
    results = @requests.last[:messages].select { |m| m[:role] == 'tool' && m[:tool_call_id] != 'select' }.map { |m| m[:content] }
    assert_equal HindsightMemory::OFFLINE, results[0]
    assert_equal 'Ничего не найдено', results[1]
    assert_equal 'denied', JSON.parse(results[2])['status']
  end

  def test_only_exact_verified_owner_request_can_cancel_a_queued_task_in_topic
    task = BackgroundTask.create!(chat_id: CHAT, task_type: 'image_generate', lifecycle_phase: 'queued',
      params: { origin_user_id: 7, forum_thread_id: 11 }.to_json)
    text = "отмени задачу ##{task.id}"
    scripted(openai(text: 'Уточни'), openai(text: 'Уточни')) do
      command(text, topic: 11, sender: 99).execute
      command("объясни: #{text}", topic: 11).execute
    end
    assert_includes command(text, topic: 12).execute.payload, 'другой теме'
    assert_equal 'pending', task.reload.status
    assert_includes command(text, topic: 11).execute.payload, 'отменена'
    assert_equal 'cancelled', task.reload.status
  end

  def test_budget_and_final_tool_free_response
    requests = 5.times.map { |i| openai(call('unknown', {}, id: "c#{i}")) }
    scripted(*requests, nil) { assert_equal AgentV2::Engine::SAFE_FAILURE_REPLY, run_engine }
    assert_empty @requests.last[:tools]
    assert_equal 6, @requests.length
  end

  def test_output_rejects_provider_markers_and_false_receipts
    ['<think>private', 'Задача #7 готова', 'Поставил в очередь', '{"task_id":7}', 'Картинка готова, смотри выше',
     'calculate(1)', '{"name":"generate_image","input":{"prompt":"x"}}', '(skip)'].each do |text|
      scripted(openai(text: text), openai(text: text)) { assert_equal AgentV2::Engine::SAFE_FAILURE_REPLY, run_engine }
    end
    ['Он отправил письмо.', 'Выполняется деление.', 'Сумма равна 42.'].each do |text|
      scripted(openai(text: text)) { assert_equal text, run_engine }
    end
  end
  def timer_origin(text, topic: nil)
    @chat.update!(authorized: true)
    Message.create!(chat_id: CHAT, message_id: 100, message_thread_id: topic, user_uid: @user.uid,
                    role: 'user', body: text)
  end

  def timer_call(delay = 60, reason = 'Пора продолжать')
    openai(call('schedule_wakeup', {delay_seconds: delay, reason: reason}, id: 'wake'))
  end

  def telegram_stub
    @sent = []
    sent = @sent
    Object.new.tap do |api|
      api.define_singleton_method(:sendMessage) do |**payload|
        sent << payload
        { 'result' => { 'message_id' => 999 } }
      end
    end
  end

  def test_wakeup_from_command_resumes_once_in_original_topic_after_due_time
    enable_router
    text = 'Бот напомни через минуту про маяк'
    timer_origin(text, topic: 12)
    scripted('{"routes":["timer"],"tools":["schedule_wakeup"]}', timer_call) do
      assert_includes command(text, topic: 12).execute.payload, 'Таймер установлен'
    end
    timer = BackgroundTask.sole
    assert_in_delta 60, timer.run_at - Time.now, 2
    worker = TaskRunner.new(telegram_stub)
    worker.process_one(timer.id)
    assert_empty @sent
    assert_equal 'queued', timer.reload.lifecycle_phase
    timer.update!(run_at: Time.now - 1)
    scripted('{"routes":["chat"],"tools":[]}', openai(text: 'Пора включить маяк!')) do
      2.times { worker.process_one(timer.id) }
    end
    assert_equal 'done', timer.reload.status
    assert_equal 'delivered', timer.delivery_status
    assert_equal({ chat_id: CHAT, message_thread_id: 12, reply_to_message_id: 100, text: 'Пора включить маяк!' }, @sent.sole)
    assert_equal 100, Message.find_by!(chat_id: CHAT, message_id: 999).reply_to_message_id
    assert_includes @requests.last[:messages].to_json, 'про маяк'
    assert_includes @requests.last[:messages].to_json, 'Пора продолжать'
    assert_empty discoverable(@requests.last) & %w[schedule_wakeup generate_image compose_song]
  end

  def test_wakeup_requires_an_offered_valid_standalone_call_and_real_sender
    timer_origin('напомни')
    [timer_call(0), timer_call(86_401), timer_call(1, ' '),
     openai(call('schedule_wakeup', {delay_seconds: 10, reason: 'test', chat_id: 1})),
     openai(call('schedule_wakeup', {delay_seconds: 10, reason: 'test'}), call('generate_image', {prompt: 'x'}, id: 'i'))].each do |bad|
      scripted(select_tools('schedule_wakeup'), bad) { run_engine('напомни') }
    end
    scripted(timer_call, openai(text: 'ОК')) { run_engine }
    scripted(openai(text: 'ОК')) { command('Бот напомни', sender: 99).execute }
    refute_includes discoverable(@requests.last), 'schedule_wakeup'
    scripted(openai(text: 'ОК')) { run_engine(user_initiated: false) }
    refute_includes discoverable(@requests.last), 'schedule_wakeup'
    assert_empty BackgroundTask.all
  end

  def test_wakeup_rechecks_access_and_cannot_rearm_on_replayed_update
    timer_origin('напомни')
    2.times do
      scripted(select_tools('schedule_wakeup'), timer_call) { run_engine('напомни') }
    end
    timer = BackgroundTask.sole
    @chat.update!(authorized: false)
    timer.update!(run_at: Time.now - 1)
    TaskRunner.new(telegram_stub).process_one(timer.id)
    assert_equal 'cancelled', timer.reload.status
    assert_empty @sent
  end

  def limited
    RateLimiter.stub(:exceeded?, true) do
      RateLimiter.stub(:minutes_until_free, 2) { yield }
    end
  end

  def delayed_image
    text = 'Нарисуй рыжего кота'
    timer_origin(text)
    @draw = openai(call('generate_image', {prompt: 'рыжий кот'}, id: 'draw'))
    limited do
      scripted(select_tools('generate_image'), @draw) do
        assert_includes run_engine(text), 'через 2 мин'
      end
    end
    task = BackgroundTask.sole
    assert_equal 'image_generate', task.task_type
    assert task.paid_retry_key
    assert_in_delta 120, task.run_at - Time.now, 2
    task
  end

  def run_worker_twice(task)
    deliveries = []
    handler = Class.new
    handler.define_method(:call) do |job, _|
      deliveries << job.params_hash
      job.mark_done!
      :done
    end
    TaskRunner.stub(:handler_for, handler) do
      2.times { TaskRunner.new(nil).process_one(task.id) }
    end
    deliveries
  end

  def test_paid_retry_is_persisted_on_final_round_without_another_model_call
    text = 'Нарисуй рыжего кота'
    timer_origin(text)
    reads = 4.times.map { |i| openai(call('calculate', {operation: 'add', operands: [1, i]}, id: "n#{i}")) }
    limited do
      scripted(select_tools('generate_image', 'calculate'), *reads, openai(call('generate_image', {prompt: text}))) do
        assert_includes run_engine(text), 'через 2 мин'
      end
    end
    assert_equal 6, @requests.size
    task = BackgroundTask.sole
    assert_empty run_worker_twice(task)
    assert_equal 0, task.reload.attempts
    task.update!(run_at: Time.now - 1)
    actual = run_worker_twice(task).sole
    assert_equal [100, 7, text], actual.values_at('origin_message_id', 'origin_user_id', 'request')
    assert_equal 'done', task.reload.status
    assert_nil task.run_at
    assert task.rate_limit_at
    assert_equal 6, @requests.size
    assert_equal 1, BackgroundTask.count
  end

  def test_manual_retry_reuses_pending_job
    task = delayed_image
    scripted(select_tools('generate_image'), @draw) do
      assert_includes run_engine('Нарисуй рыжего кота', message_id: 101), "##{task.id}"
    end
    assert_equal task.id, BackgroundTask.sole.id
    assert_equal 100, task.params_hash['origin_message_id']
  end

  def test_delayed_media_rechecks_access_before_starting
    task = delayed_image
    @chat.update!(authorized: false)
    task.update!(run_at: Time.now - 1)
    assert_empty run_worker_twice(task)
    assert_equal 'cancelled', task.reload.status
    assert_nil task.rate_limit_at
  end

  def test_delayed_media_does_not_spend_quota_until_admitted
    first = delayed_image
    refute RateLimiter.exceeded?(CHAT, 'image')
    Message.create!(chat_id: CHAT, message_id: 101, user_uid: 7, role: 'user', body: 'Нарисуй лису')
    limited do
      scripted(select_tools('generate_image'), openai(call('generate_image', {prompt: 'лиса'}))) do
        run_engine('Нарисуй лису', message_id: 101)
      end
    end
    second = BackgroundTask.last
    refute_equal first.id, second.id
    BackgroundTask.update_all(run_at: Time.now - 1)
    assert_equal 1, run_worker_twice(first).size
    assert RateLimiter.exceeded?(CHAT, 'image')
    assert_empty run_worker_twice(second)
    assert_operator second.reload.run_at, :>, Time.now
    assert_equal 0, second.attempts
    assert_equal 'queued', second.lifecycle_phase
  end

  def test_video_and_suno_quota_queue_real_jobs_with_frozen_inputs
    text = 'Сделай видео, лиса танцует'
    timer_origin(text)
    limited do
      VideoGen.stub(:enabled?, true) do
        scripted(select_tools('generate_video'), openai(call('generate_video', {prompt: 'Fox dances', mode: 'text'}))) do
          run_engine(text)
        end
      end
    end
    video = BackgroundTask.sole
    assert_equal 'Fox dances', video.params_hash['prompt']
    assert video.run_at
    text = 'Сделай обложку для песни'
    Message.create!(chat_id: CHAT, message_id: 101, user_uid: 7, role: 'user', body: text)
    BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done',
                           external_id: 'chosen', params: {title: 'Song'}.to_json)
    limited do
      scripted(select_tools('cover_art'), openai(call('cover_art'))) { run_engine(text, message_id: 101) }
    end
    cover = BackgroundTask.where(task_type: 'suno_cover_art').sole
    assert cover.run_at
    assert_equal 'chosen', cover.params_hash['source_task_id']
    assert_equal %w[generate_video cover_art], [video, cover].map { |job| job.params_hash.dig('paid_retry', 'tool') }
    assert_empty BackgroundTask.where(task_type: 'agent_wakeup')
  end

  def test_captionless_dm_audio_keeps_request_and_rejects_another_file
    text = 'Раздели трек на вокал и минус'
    timer_origin('[аудио]').update!(attachment_file_id: 'chosen')
    audio = {source: :message, file_id: 'chosen', message_id: 100}
    proposal = openai(call('separate_vocals', {mode: 'vocals'}))
    limited do
      TelegramFile.stub(:public_url, 'https://example.com/file') do
        scripted(select_tools('separate_vocals'), proposal) do
          run_engine(text, original_request_text: text, private_chat: true, audio: audio)
        end
      end
    end
    task = BackgroundTask.sole
    assert task.run_at
    assert_equal 'chosen', task.params_hash['upload_file_id']
    refute AgentV2::Wakeup.origin(chat_id: CHAT, requester_uid: 7, message_id: 100,
      original_request_text: text, private_chat: true, audio: audio.merge(file_id: 'wrong'))
  end

  def test_general_timer_round_trips_a_captionless_audio_followup
    row = timer_origin('[аудио]')
    row.update!(attachment_file_id: 'chosen')
    text = 'Напомни послушать запись'
    scripted(select_tools('schedule_wakeup'), timer_call) do
      run_engine(text, original_request_text: text, private_chat: true,
        audio: {source: :message, file_id: 'chosen', message_id: 100})
    end
    task = BackgroundTask.sole
    assert_equal text, AgentV2::Wakeup.authorized_request(task).fetch(:text)
    row.update!(attachment_file_id: 'changed')
    assert_nil AgentV2::Wakeup.authorized_request(task)
  end

  def test_rejects_suno_source_from_another_topic_before_scheduling
    text = 'Сделай WAV'
    timer_origin(text, topic: 12)
    BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done',
                           external_id: 'other', params: {forum_thread_id: 13}.to_json)
    limited do
      scripted(select_tools('convert_to_wav'), openai(call('convert_to_wav', {suno_task_id: 'other'})),
               openai(text: 'Не запущено.')) do
        run_engine(text, forum_chat: true, forum_thread_id: 12)
      end
    end
    assert_equal 1, @engine.last_turn_metrics[:dispatched]['convert_to_wav']
    assert_empty BackgroundTask.where(task_type: 'suno_wav_convert')
  end

  def test_ambiguous_provider_submit_never_turns_into_a_second_paid_job
    text = 'Сделай видео, лиса танцует'
    timer_origin(text)
    Message.create!(chat_id: CHAT, message_id: 101, user_uid: 7, role: 'user', body: text)
    video = openai(call('generate_video', {prompt: 'Fox dances', mode: 'text'}))
    VideoGen.stub(:enabled?, true) do
      scripted(select_tools('generate_video'), video, openai(text: 'Задача создана.')) { run_engine(text) }
      BackgroundTask.sole.mark_failed!('video_submit_outcome_unknown')
      limited do
        scripted(select_tools('generate_video'), video, openai(text: 'Не запущено.')) { run_engine(text, message_id: 101) }
      end
    end
    assert_equal 1, @engine.last_turn_metrics[:dispatched]['generate_video']
    assert_equal 'failed', BackgroundTask.sole.status
  end

  def test_delayed_media_is_visible_in_the_shared_telegram_status
    text = 'Бот нарисуй рыжего кота'
    timer_origin(text)
    limited do
      scripted(select_tools('generate_image'), openai(call('generate_image', {prompt: 'рыжий кот'}))) do
        command(text).execute
      end
    end
    job = BackgroundTask.sole
    assert job.run_at
    status = TelegramJobStatus.for_request(CHAT, 100)
    assert_equal job.id, status.jobs.sole.id
    api = telegram_stub
    status.handoff(api)
    assert_includes @sent.sole[:text], 'ждёт снятия лимита'
  end

  def test_wakeup_preserves_reply_photo_audio_and_forum_scope
    text = 'Перерисуй фото в стиле комикса'
    original = timer_origin(text, topic: 12)
    original.update!(reply_to_message_id: 91, created_at: 2.days.ago)
    Message.create!(chat_id: CHAT, message_id: 91, message_thread_id: 12, role: 'bot', attachment_photo_file_id: 'photo')
    enable_router
    photo = { data: 'YWJj', media_type: 'image/jpeg' }
    history = [{id: 91, thread: 12, msg: 'Лиса', photo: true, role: 'bot'}].to_json
    scripted('{"routes":["timer"],"tools":["schedule_wakeup"]}', timer_call) do
      reply = run_engine(text, image: photo, original_request_text: text, context: history,
        photo_source_message_id: 91, reply_to_message_id: 91,
        forum_chat: true, forum_thread_id: 12, video_references: {91 => {image_file_id: 'photo'}},
        audio: {source: :reply, file_id: 'voice', message_id: 91})
      assert_includes reply, 'Таймер установлен'
    end
    timer = BackgroundTask.sole
    refute_includes timer.params, 'YWJj'
    timer.update!(run_at: Time.now - 1)
    fetch = ->(_api, id, chat_id:) { assert_equal 'photo', id; assert_equal CHAT, chat_id; photo }
    TelegramFile.stub(:download_image, fetch) do
      options = AgentV2::Wakeup.restore(AgentV2::Wakeup.authorized_request(timer), timer, nil)
      assert_equal :reply, options.dig(:audio, :source)
      assert_equal history, options.fetch(:context)
      scripted('{"routes":["chat"],"tools":[]}', openai(text: 'Вспомнил про фото.')) do
        TaskRunner.new(telegram_stub).process_one(timer.id)
      end
    end
    assert_includes @requests.last[:messages].to_json, original.created_at.getlocal.to_date.iso8601
    assert_empty BackgroundTask.where(task_type: 'image_generate')
    assert_equal 12, @sent.sole[:message_thread_id]
    assert_equal 1, @sent.size
  end

  def test_wakeup_rejects_edit_during_schedule_and_cached_reply_after_role_change
    original = timer_origin('напомни')
    scripted(select_tools('schedule_wakeup'), -> { original.update!(body: 'отмена'); timer_call }) do
      run_engine('напомни', original_request_text: 'напомни')
    end
    assert_empty BackgroundTask.all
    original.update!(body: 'напомни')
    scripted(select_tools('schedule_wakeup'), timer_call) { run_engine('напомни', original_request_text: 'напомни') }
    timer = BackgroundTask.sole
    timer.update!(run_at: nil, params: timer.params_hash.merge('reply_text' => 'private').to_json)
    @user.update!(role: 'new')
    TaskRunner.new(telegram_stub).process_one(timer.id)
    assert_equal 'cancelled', timer.reload.status
    assert_empty @sent
  end

  def test_completed_delayed_job_is_not_replayed_when_manual_retry_comes_second
    timer = delayed_image
    Message.create!(chat_id: CHAT, message_id: 101, user_uid: 7, role: 'user', body: 'Нарисуй рыжего кота')
    timer.update!(run_at: Time.now - 1)
    assert_equal 1, run_worker_twice(timer).size
    image = BackgroundTask.where(task_type: 'image_generate').sole
    image.mark_done!({}, delivery_status: 'delivered')
    scripted(select_tools('generate_image'), @draw, openai(text: 'Задача уже создана.')) do
      run_engine('Нарисуй рыжего кота', message_id: 101)
    end
    assert_equal [image.id], BackgroundTask.where(task_type: 'image_generate').pluck(:id)
  end

  def test_wakeup_cannot_expand_paid_authority_from_reason
    timer_origin('напомни')
    scripted(select_tools('schedule_wakeup'), timer_call(60, 'generate_image and compose_song')) { run_engine('напомни') }
    timer = BackgroundTask.sole
    timer.update!(run_at: Time.now - 1)
    scripted(openai(call('generate_image', {prompt: 'cat'})), openai(text: 'Напоминаю.')) do
      TaskRunner.new(telegram_stub).process_one(timer.id)
    end
    assert_empty BackgroundTask.where(task_type: BackgroundTask::AGENT_MEDIA_TYPES)
    assert_equal 'done', timer.reload.status
  end
  def test_adopted_manual_edit_reuses_original_delayed_job_and_photo
    text = 'Измени цвет фона.'
    human = timer_origin(text)
    human.update!(reply_to_message_id: 91)
    Message.create!(chat_id: CHAT, message_id: 91, role: 'bot', attachment_photo_file_id: 'photo')
    Message.create!(chat_id: CHAT, message_id: 101, role: 'bot', reply_to_message_id: 100, body: 'Таймер установлен.')
    image = {data: 'YWJj', media_type: 'image/jpeg'}
    draw = openai(call('generate_image', {prompt: text, edit_source: true}, id: 'draw'))
    RateLimiter.stub(:exceeded?, true) do
      RateLimiter.stub(:minutes_until_free, 1) do
        scripted(select_tools('generate_image'), draw) do
          run_engine(text, image: image, photo_source_message_id: 91, reply_to_message_id: 91)
        end
      end
    end
    timer = BackgroundTask.sole
    assert timer.paid_retry_key
    retry_draw = openai(call('generate_image', {prompt: text, routing: {source: 100}}, id: 'again'))
    scripted(select_tools('generate_image'), retry_draw, openai(text: 'В очереди.')) do
      run_engine('Попробуй ещё раз.', message_id: 102, reply_to_message_id: 101)
    end
    assert_equal timer.id, BackgroundTask.sole.id
    assert_equal [91], timer.params_hash['input_images'].map { |asset| asset['source_message_id'] }
  end

  def test_complaint_about_queue_is_not_an_order_to_list_recent_tasks_or_retry
    enable_router
    BackgroundTask.create!(chat_id: CHAT, task_type: 'image_generate')
    ['Хватит со своими номерами задач и очередями. Задания теряются.',
     'Хватит со своими номерами задач и очередями. Ты слышишь?', 'Покажи пример JSON статуса задачи.',
     'Проверь погоду'].each do |request|
      scripted('{"routes":["status"],"tools":["task_status"]}', openai(call('task_status')),
               openai(text: 'Как только подключится, перезапущу.'), openai(text: 'Повтор не назначен.')) do
        refute_match(/#\d+|перезапущу/, run_engine(request))
      end
      assert_empty @engine.last_turn_metrics[:dispatched], request
    end
    assert @engine.send(:integrity_violation?, 'Через минуту перезапущу.')
    assert @engine.send(:integrity_violation?, 'Я сам повторю позже.')
    assert_equal 1, BackgroundTask.count
  end

  def test_status_list_requires_no_explicit_id
    enable_router
    ['Мои задачи?', 'Где мои картинки?', 'Какие задачи в очереди'].each do |request|
      responses = [openai(call('task_status')), openai(text: 'Нет задач.')]
      responses.unshift('{"routes":["status"],"tools":["task_status"]}') unless request == 'Какие задачи в очереди'
      scripted(*responses) { run_engine(request) }
      assert_includes @engine.last_turn_metrics[:dispatched], 'task_status', request
    end
  end
  def completed_cover(topic: nil)
    enable_router
    @chat.update!(authorized: true)
    @brief = 'Сохрани форму и тональность, сделай джаз-рок с духовыми'
    Message.create!(chat_id: CHAT, message_id: 50, role: 'user', user_uid: 7, body: @brief, message_thread_id: topic)
    Message.create!(chat_id: CHAT, message_id: 80, role: 'bot', body: '[песня: Тест (2/2)]',
      bg_task_external_id: 'take', message_thread_id: topic, created_at: 2.hours.ago)
    BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'done',
      delivery_status: 'delivered', external_id: 'take', created_at: 2.hours.ago,
      params: {user_uid: 7, origin_message_id: 50, forum_thread_id: topic, title: 'Тест',
        upload_file_id: 'original-telegram-id', upload_url: 'https://secret.invalid/expired',
        style: 'jazz rock, horns', instrumental: true, negative_tags: 'synths', max_mode: true,
        with_cover_art: true}.to_json)
  end

  def revised_cover(**changes)
    openai(call('cover_audio', {style: 'jazz rock, original key and form, intricate horn counterpoint',
      upload_url: 'https://wrong.invalid/file', title: 'Wrong', instrumental: false, lyrics: 'invented',
      negative_tags: '', topic: '', with_cover_art: false}.merge(changes)))
  end

  def test_cover_feedback_offers_then_confirmation_revises_the_original_once
    old = completed_cover
    feedback = 'Лучше но слишком примитивно'
    timer_origin(feedback)
    scripted('{"routes":["cover_revision"],"tools":["cover_audio"]}') do
      answer = run_engine(feedback, private_chat: true)
      assert_includes answer, 'запускай'
      Message.create!(chat_id: CHAT, message_id: 101, role: 'bot', body: answer, reply_to_message_id: 100)
    end
    assert_empty BackgroundTask.pending
    2.times do |i|
      Message.create!(chat_id: CHAT, message_id: 102+i, role: 'user', user_uid: 7, body: 'Запускай')
      scripted(revised_cover, openai(text: 'В очереди.')) do
        run_engine('Запускай', message_id: 102+i, private_chat: true, reply_to_message_id: 101)
      end
    end
    prompt = @requests[1][:messages].to_json
    [@brief, feedback, 'jazz rock, horns'].each { |part| assert_includes prompt, part }
    refute_match(/secret.invalid|original-telegram-id/, prompt)
    job = BackgroundTask.pending.sole
    params = job.params_hash
    assert_equal 'suno_cover_audio', job.task_type
    assert_equal old.id, params['revision_of_task_id']
    assert_nil params['retry_of_task_id']
    assert_equal [@brief, feedback], params['cover_requirements']
    assert_equal 'original-telegram-id', params['upload_file_id']
    assert_empty params['upload_url']
    assert_equal [true, 'Тест', 'synths', '', false, false],
      params.values_at('instrumental','title','negative_tags','lyrics','max_mode','with_cover_art')
    assert_includes params['style'], 'intricate horn'
  end

  def test_cover_revision_uses_reply_in_same_topic_and_preserves_input_across_quota
    source = completed_cover(topic: 12)
    text = 'Переделай кавер, усложни партии духовых'
    timer_origin(text, topic: 12)
    limited do
      scripted('{"routes":["cover_revision"],"tools":["cover_audio"]}', revised_cover, openai(text: 'Готовлю.')) do
        run_engine(text, forum_chat: true, forum_thread_id: 12, reply_to_message_id: 80,
          audio: {source: :reply, file_id: 'rendered-take'})
      end
    end
    job = BackgroundTask.pending.sole
    assert job.run_at
    assert_equal [source.id, 12, 'original-telegram-id'], job.params_hash.values_at('revision_of_task_id','forum_thread_id','upload_file_id')
  end

  def test_cover_revision_fallback_uses_original_and_finished_lyrics_in_regular_group
    source = completed_cover
    source.update!(params: source.params_hash.merge('instrumental' => false, 'topic' => 'поезд', 'lyrics' => '').to_json,
      result: [{ lyrics: 'В даль уходит поезд' }].to_json)
    Message.where(chat_id: CHAT).update_all(message_thread_id: 40)
    Message.create!(chat_id: CHAT, role: 'bot', message_id: 81, reply_to_message_id: 80,
      message_thread_id: 40, body: 'В даль уходит поезд')
    text = 'Переделай аранжировку, оставь слова'
    timer_origin(text, topic: 40)
    opts = {text: text, chat_id: CHAT, requester_uid: 7, message_id: 100}
    revision = AgentV2::CoverRevision.lookup(opts.merge(private_chat: true))
    assert_equal [@brief], revision.requirements
    assert_equal 'В даль уходит поезд', revision.brief['lyrics']
    assert_equal 'Новый текст', revision.arguments('replace_fields' => ['lyrics'], 'lyrics' => 'Новый текст')['lyrics']
    assert_equal '', revision.arguments('replace_fields' => ['instrumental'], 'instrumental' => true)['lyrics']
    scripted('invalid', select_tools('cover_audio'), revised_cover, openai(text: 'Готовлю.')) do
      run_engine(text, reply_to_message_id: 81)
    end
    params = BackgroundTask.pending.sole.params_hash
    assert_equal ['original-telegram-id', 'В даль уходит поезд'], params.values_at('upload_file_id', 'lyrics')
  end

  def test_cover_feedback_is_not_consent_even_when_router_misses_revision
    completed_cover
    text = 'Не хочу переделывать, просто слишком примитивно'
    timer_origin(text)
    opts = {reply_to_message_id: 80, audio: {source: :reply, file_id: 'rendered-take'}}
    scripted('{"routes":["music"],"tools":["cover_audio"]}', revised_cover) do
      assert_equal 'Ничего не запускаю.', run_engine(text, **opts)
    end
    scripted('invalid', select_tools('cover_audio'), revised_cover, openai(text: 'Ок.')) do
      run_engine(text, **opts)
    end
    assert_empty BackgroundTask.pending
  end

  def test_distinct_feedback_confirmations_under_quota_keep_separate_jobs
    source = completed_cover
    limited do
      ['Мало джаза', 'Слишком громко'].each_with_index do |feedback, i|
        id = 100 + i * 3
        Message.create!(chat_id: CHAT, message_id: id, role: 'user', user_uid: 7, body: feedback, reply_to_message_id: 80)
        Message.create!(chat_id: CHAT, message_id: id+1, role: 'bot', body: AgentV2::CoverRevision::OFFER % source.id, reply_to_message_id: id)
        Message.create!(chat_id: CHAT, message_id: id+2, role: 'user', user_uid: 7, body: 'Запускай')
        scripted(revised_cover, openai(text: 'В очереди.')) do
          run_engine('Запускай', message_id: id+2, reply_to_message_id: id+1)
        end
      end
    end
    assert_equal ['Мало джаза', 'Слишком громко'], BackgroundTask.pending.order(:id).map { |j| j.params_hash['cover_requirements'].last }
  end

  def test_cover_revision_keeps_prior_feedback_and_uses_latest_brief_after_intervening_chat
    source = completed_cover
    prior = [@brief, 'Больше синкоп']
    source.update!(params: source.params_hash.merge('cover_requirements' => prior, 'style' => 'syncopated brass').to_json)
    Message.create!(chat_id: CHAT, message_id: 90, role: 'bot', body: 'Какой трек?')
    text = 'Переделай последний кавер, убери вокал и замени духовые на струнные'
    timer_origin(text)
    scripted('{"routes":["music"],"tools":["cover_audio"]}', revised_cover(style: 'syncopated strings'), openai(text: 'Ок.')) do
      run_engine(text, private_chat: true)
    end
    assert_includes @requests[1][:messages].to_json, 'syncopated brass'
    params = BackgroundTask.pending.sole.params_hash
    assert_equal prior + [text], params['cover_requirements']
    assert_equal 'syncopated strings', params['style']
    assert_equal 'original-telegram-id', params['upload_file_id']
  end

  def test_cover_revision_scope_and_intent_checks
    source = completed_cover
    text = "Переделай кавер ##{source.id}"
    timer_origin(text)
    opts = {text: text, chat_id: CHAT, requester_uid: 7, message_id: 100}
    assert AgentV2::CoverRevision.lookup(opts)
    assert AgentV2::CoverRevision.lookup(opts.merge(text: "#{text}, не хочу саксофон")).requested?
    refute AgentV2::CoverRevision.lookup(opts.merge(text: "Не хочу саксофон ##{source.id}")).declined?
    [opts.merge(text: 'Нет'), opts.merge(text: 'Не делай кавер'), opts.merge(chat_id: CHAT-3),
     opts.merge(requester_uid: 8), opts.merge(forum_thread_id: 9), opts.merge(audio: {source: :message}),
     opts.merge(text: "#{text} или #99")].each { |options| refute AgentV2::CoverRevision.lookup(options) }
    source.update!(status: 'failed')
    refute AgentV2::CoverRevision.lookup(opts)
  end
end
