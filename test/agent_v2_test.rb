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
Dir[File.expand_path('../lib/agent/tools/*.rb', __dir__)].sort.each { |file| require file }

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

class AgentV2Test < BotTest
  CHAT = -901

  def setup
    super
    Settings.instance_variable_set(:@_settings, OpenStruct.new(
      chat_gpt: { 'context_messages_size' => 10, 'agent_prompt' => '{USER} | {REQUEST} | {CONTEXT} | {KNOWLEDGE}' },
      telegram: { 'token' => '42:fake' }, knowledge: {}, auth: { 'rate_limits' => {} },
      image_gen: { 'models' => { 'wan-2.7' => {} } }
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
      instance.define_singleton_method(:call) { call_raw(tools: []) }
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

  def run_engine(text = 'вопрос', **options)
    AgentV2::Engine.new(text: text, context: '[]', knowledge: '', chat_id: CHAT, user: @user,
      requester_uid: 7, message_id: 100, radio: nil, **options).run
  end

  def test_registry_parity_for_both_roles_and_both_providers
    VideoGen.stub(:enabled?, true) do
      HindsightMemory.stub(:available_for_lookup?, true) do
        %w[admin member].product(%w[openai anthropic]).each do |role, api|
          @user.update!(role: role)
          raw = api == 'openai' ? openai(text: 'Привет') : { 'content' => [{ 'type' => 'text', 'text' => 'Привет' }] }
          scripted(raw, api: api) { run_engine('Привет') }
          offered = @requests.last[:tools].map { |definition| AgentV2::Tools.tool_name(definition) }
          expected = Agent::ToolRegistry.tools.reject { |tool| tool.admin_only && role != 'admin' }.map(&:name)
          # Cancellation is native. Skill discovery is specific to V2.
          assert_equal ((expected - ['cancel_task']) + ['load_skill']).sort, offered.sort, [role, api].inspect
        end
      end
    end
  end

  def test_real_command_selects_only_one_engine_and_preserves_reply
    chat = command('Сколько будет 6 на 7?')
    assert chat.match?
    assert_equal Agent::Runner, Agent.engine_for(CHAT - 1)
    scripted(openai(call('calculate', { operation: 'multiply', operands: [6, 7] })), openai(text: '42')) do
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
    @user.update!(role: 'admin')
    scripted(proposal, openai(text: 'Нет доступа.')) { command(request, sender: 99, radio: radio).execute }
    assert_empty removed
    scripted(proposal, openai(text: 'Готово.')) { command(request, radio: radio).execute }
    assert_equal [[7]], removed
  end

  def test_image_order_uses_real_queue_and_selected_engine_even_if_switched_mid_turn
    proposal = lambda do
      @chat.update!(agent_engine: 'legacy')
      openai(call('generate_image', { prompt: 'рыжий кот' }))
    end
    Agent::Runner.stub(:new, ->(**) { flunk 'legacy ran during a V2 turn' }) do
      scripted(proposal, openai(text: 'В очереди.')) do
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
    scripted(openai(*calls), openai(text: 'Задача #42 доставлена')) do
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
    scripted(openai(*calls), openai(text: 'Нужны подробности')) { run_engine }
    assert_equal %w[denied invalid_arguments invalid_arguments],
      @requests.last[:messages].last(3).sort_by { |m| m[:tool_call_id] }.map { |m| JSON.parse(m[:content])['status'] }
  end

  def test_keeps_independent_answer_and_only_the_authorized_status
    reads = [call('task_status', { task_id: 42 }), call('task_status', { task_id: 43 }, id: 'b'),
             call('calculate', { operation: 'add', operands: [1, 2] }, id: 'c')]
    scripted(openai(*reads), openai(text: 'Сумма равна 3.')) do
      reply = run_engine('Какой статус задачи #42 и сколько будет 1 + 2?')
      assert_equal "Задачу #42 в этом чате не нашёл.\nСумма равна 3.", reply
    end
    assert_equal 'invalid_target', JSON.parse(@requests.last[:messages][-2][:content])['status']
  end

  def test_status_and_other_reads_survive_separate_rounds_in_either_order
    first = openai(call('task_status', { task_id: 42 }))
    second = openai(call('calculate', { operation: 'add', operands: [1, 2] }, id: 'b'))
    [first, second].permutation.each do |rounds|
      scripted(*rounds, openai(text: 'Сумма равна 3.')) do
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
    scripted({ 'content' => blocks, 'stop_reason' => 'tool_use' },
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
        scripted(openai(call('knowledge_search', { query: 'шоу' })), -> { row.update!(content: 'в субботу'); openai(text: 'в пятницу') }) do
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
          assert_equal ['load_messages'], @requests.last[:tools].map { |t| t[:function][:name] }
          refute_includes @requests.last[:messages].to_json, 'Secret from another topic'
        end
      end
    end
  end

  def test_unverified_sender_cannot_send_media_through_an_external_read
    search = Agent::ToolRegistry.find('google_search')
    handler = search.handler
    search.handler = ->(*) { flunk 'sent media' }
    scripted(openai(call('google_search', { media_type: 'photo' })), openai(text: 'Нет доступа.')) do
      command('Пришли фото', sender: 99).execute
    end
    refute_includes @requests.first[:tools].map { |t| t[:function][:name] }, 'google_search'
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
        scripted(*requests, openai(text: 'Не знаю.')) { run_engine }
      end
    end
    assert_equal %w[кто ведущий], queries
    results = @requests.last[:messages].select { |m| m[:role] == 'tool' }.map { |m| m[:content] }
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
end
