require_relative 'test_helper'

require 'ostruct'

# --- Require production code ---
# Re-define Settings with the full production module (test_helper defines a minimal one)
Object.send(:remove_const, :Settings) if defined?(Settings)
require_relative '../lib/settings'
require_relative '../lib/gpt_master'
require_relative '../lib/command_result'
require_relative '../lib/command_context'
require_relative '../lib/agent/tool_registry'
require_relative '../lib/agent/runner'
require_relative '../lib/agent/tools/task_status'
require_relative '../lib/agent/tools/rules'
require_relative '../lib/rate_limiter'
require_relative '../lib/agent/tools/image_gen'
require_relative '../lib/commands/base'
require_relative '../lib/chat_context'
require_relative '../lib/commands/gpt_helpers'
require_relative '../lib/commands/gpt_chat'
require_relative '../lib/commands/task_cancel'

# --- Global logger stubs ---
LOGGER       = Logger.new(IO::NULL) unless defined?(LOGGER)

# ==========================================================================
# FakeGptMaster — scripted replacement for GptMaster in Runner tests
# ==========================================================================
class FakeGptMaster
  RefusalError = GptMaster::RefusalError
  BalanceError = GptMaster::BalanceError
  @@responses = []
  @@calls     = []

  class << self
    attr_accessor :tool_decision
  end

  def self.enqueue(*responses)
    @@responses = responses.dup
  end

  def self.calls
    @@calls
  end

  def self.reset!
    self.tool_decision = nil
    @@responses = []
    @@calls     = []
  end

  def self.resolve_setting(_name)
    { api_key: 'fake', api_type: 'anthropic', api_url: 'http://fake',
      model: 'fake', max_tokens: 100, thinking_budget: nil }
  end

  def self.split_cache_break(content)
    marker = '{CACHE_BREAK}'
    return [nil, content] unless content.include?(marker)
    prefix, suffix = content.split(marker, 2)
    [prefix.strip, suffix.strip]
  end

  def initialize(messages, setting: 'main', chat_id: nil, user_uid: nil, purpose: nil, system_prompt: nil,
                 report_errors: true, debug_dump: true, extended_thinking: true)
    @messages      = messages
    @setting       = setting
    @chat_id       = chat_id
    @user_uid      = user_uid
    @purpose       = purpose
    @system_prompt = system_prompt
    @report_errors = report_errors
  end

  def call_raw(tools: [], progress: nil)
    progress&.call(:thinking)
    @@calls << { messages: @messages.dup, setting: @setting, tools: tools,
                 chat_id: @chat_id, user_uid: @user_uid, purpose: @purpose,
                 system_prompt: @system_prompt, method: :call_raw }
    response = @@responses.shift
    response = response.call if response.respond_to?(:call)
    raise response if response.is_a?(Exception)
    response
  end

  def call
    if @system_prompt == Agent::ToolAuthorization::PROMPT
      proposed = JSON.parse(@messages.first[:content]).fetch('proposed_call')
      decision = self.class.tool_decision || { allow: true, source: nil, single_result: false, omit_flags: [] }
      decision = decision.call(proposed) if decision.respond_to?(:call)
      return decision if decision.is_a?(String)

      return { prerequisite: 'none' }.merge(decision).to_json
    end
    @@calls << { messages: @messages.dup, setting: @setting,
                 chat_id: @chat_id, user_uid: @user_uid, purpose: @purpose,
                 system_prompt: @system_prompt, method: :call }
    response = @@responses.shift
    raise response if response.is_a?(Exception)
    response
  end
end

# ==========================================================================
# Helpers
# ==========================================================================
module AgentTestHelpers
  def record_inline_search_queries
    queries = []
    Agent::ToolRegistry.register(name: 'google_search', description: 'external search', effect: :external_read,
                                 handler: ->(args, _) { queries << args.fetch('query'); 'Результаты из открытых источников.' })
    queries
  end

  def anthropic_text(text)
    { 'content' => [{ 'type' => 'text', 'text' => text }] }
  end

  def anthropic_tool_call(name, input, id: 'call_1')
    { 'content' => [{ 'type' => 'tool_use', 'id' => id, 'name' => name, 'input' => input }] }
  end

  def anthropic_multi_tool(calls)
    { 'content' => calls.map { |c| { 'type' => 'tool_use', 'id' => c[:id], 'name' => c[:name], 'input' => c[:input] } } }
  end

  def stub_settings!(overrides = {})
    defaults = {
      image_gen: { 'models' => {
        'wan-2.7' => {}, 'qwen-image-3-pro' => {}, 'seedream-5-pro' => {},
        'nano-banana-pro' => {}, 'nano-banana-2' => {}, 'flux-2-pro' => {},
        'gpt-image-2.5-sunburst' => {}
      } },
      radio: { 'path' => '/music', 'host_path' => nil },
      telegram: { 'token' => '123456:ABCDEF' },
      chat_gpt: {
        'agent_prompt' => "<%- if image -%>[IMAGE]\n<%- end -%><%- if phrase -%>PHRASE: <%= phrase %>\n<%- end -%>FROM={USER} | {REQUEST} | {CONTEXT} | {KNOWLEDGE}",
        'context_messages_size' => 10,
        'providers' => { 'anthropic' => { 'api_key' => 'fake', 'api_type' => 'anthropic' } },
        'settings' => { 'agent' => { 'provider' => 'anthropic', 'model' => 'fake', 'max_tokens' => 100 } }
      }
    }
    merged = defaults.merge(overrides)
    Settings.instance_variable_set(:@_settings, OpenStruct.new(merged))
    ImageGen::Catalog.instance_variable_set(:@all, nil)
  end

  def build_runner(text:, user:, **opts)
    defaults = {
      context: '[]', knowledge: '', radio: nil,
      chat_id: 100, api: nil, image: nil, phrase: nil
    }
    Agent::Runner.new(**defaults.merge(opts).merge(text: text, user: user))
  end

  def build_ctx(cmd:, user:, message: nil, bot: nil)
    message ||= OpenStruct.new(text: cmd, message_id: 1, reply_to_message: nil, message_thread_id: nil,
                               chat: OpenStruct.new(type: 'supergroup'))
    CommandContext.new(
      bot: bot, message: message, user: user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: cmd
    )
  end
end

# ==========================================================================
# ToolRegistryTest
# ==========================================================================
class ToolRegistryTest < BotTest
  def setup
    super
    @saved_tools = Agent::ToolRegistry.instance_variable_get(:@tools)&.dup || []
    Agent::ToolRegistry.instance_variable_set(:@tools, [])
  end

  def teardown
    Agent::ToolRegistry.instance_variable_set(:@tools, @saved_tools)
    super
  end

  # Registering a tool adds it to the tools list
  def test_register_adds_tool
    Agent::ToolRegistry.register(name: 'test_tool', description: 'A test', handler: ->(_a, _c) { 'ok' })
    assert_equal 1, Agent::ToolRegistry.tools.size
    assert_equal 'test_tool', Agent::ToolRegistry.tools.first.name
  end

  # find returns the correct tool when multiple are registered
  def test_find_by_name
    Agent::ToolRegistry.register(name: 'a', description: 'first', handler: ->(_a, _c) { 'a' })
    Agent::ToolRegistry.register(name: 'b', description: 'second', handler: ->(_a, _c) { 'b' })
    found = Agent::ToolRegistry.find('b')
    assert_equal 'b', found.name
  end

  # find returns nil for a tool name that was never registered
  def test_find_unknown_returns_nil
    assert_nil Agent::ToolRegistry.find('nonexistent')
  end

  # definitions_for excludes admin_only tools when user role is 'member'
  def test_definitions_filters_admin_for_member
    Agent::ToolRegistry.register(name: 'public', description: 'pub', handler: ->(_a, _c) { '' })
    Agent::ToolRegistry.register(name: 'secret', description: 'sec', handler: ->(_a, _c) { '' }, admin_only: true)
    defs = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: 'anthropic')
    assert_equal 1, defs.size
    assert_equal 'public', defs.first[:name]
  end

  # definitions_for includes admin_only tools when user role is 'admin'
  def test_definitions_includes_admin_for_admin
    Agent::ToolRegistry.register(name: 'public', description: 'pub', handler: ->(_a, _c) { '' })
    Agent::ToolRegistry.register(name: 'secret', description: 'sec', handler: ->(_a, _c) { '' }, admin_only: true)
    defs = Agent::ToolRegistry.definitions_for(user_role: 'admin', api_type: 'anthropic')
    assert_equal 2, defs.size
  end

  def test_definitions_exclude_named_tools_for_one_turn
    Agent::ToolRegistry.register(name: 'remember', description: 'memory', handler: ->(_a, _c) { '' })
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) { '' })

    defs = Agent::ToolRegistry.definitions_for(
      user_role: 'member', api_type: 'anthropic', exclude_names: ['remember']
    )

    assert_equal ['generate_image'], defs.map { |definition| definition[:name] }
  end

  # Anthropic format uses input_schema with type/properties/required
  def test_definitions_anthropic_format
    Agent::ToolRegistry.register(
      name: 'weather', description: 'Get weather',
      parameters: { 'city' => { type: 'string', description: 'City name' } },
      handler: ->(_a, _c) { '' }
    )
    defs = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: 'anthropic')
    d = defs.first
    assert_equal 'weather', d[:name]
    assert d.key?(:input_schema)
    assert_equal 'object', d[:input_schema][:type]
    assert d[:input_schema][:properties].key?('city')
  end

  # OpenAI format wraps tool in { type: 'function', function: { ... } }
  def test_definitions_openai_format
    Agent::ToolRegistry.register(
      name: 'weather', description: 'Get weather',
      parameters: { 'city' => { type: 'string', description: 'City name' } },
      handler: ->(_a, _c) { '' }
    )
    defs = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: 'openai')
    d = defs.first
    assert_equal 'function', d[:type]
    assert_equal 'weather', d[:function][:name]
    assert d[:function][:parameters].key?(:properties)
  end

  # optional: true params are excluded from `required`; required params stay.
  def test_definitions_optional_param_excluded_from_required
    Agent::ToolRegistry.register(
      name: 'mk', description: 'maker',
      parameters: {
        'prompt' => { type: 'string', description: 'p' },
        'flag'   => { type: 'boolean', description: 'f', optional: true },
      },
      handler: ->(_a, _c) { '' }
    )
    %w[anthropic openai].each do |api|
      defs = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: api)
      schema = api == 'anthropic' ? defs.first[:input_schema] : defs.first[:function][:parameters]
      assert_includes schema[:required], 'prompt', "#{api}: required param must stay required"
      refute_includes schema[:required], 'flag', "#{api}: optional param must not be required"
      # internal `optional` marker must not leak into the emitted property schema
      refute schema[:properties]['flag'].key?(:optional), 'optional key must be stripped from schema'
    end
  end

  # enum_source/desc_suffix_source lambdas are resolved at definitions_for time
  # (deferred so they can read Settings, which isn't loaded at tool-require time).
  def test_definitions_resolves_dynamic_enum_and_desc_suffix
    Agent::ToolRegistry.register(
      name: 'pick', description: 'picker',
      parameters: {
        'model' => { type: 'string', description: 'Choose:', optional: true,
                     enum_source: -> { %w[a b c] },
                     desc_suffix_source: -> { "\na — first\nb — second" } },
      },
      handler: ->(_a, _c) { '' }
    )
    defs = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: 'openai')
    prop = defs.first[:function][:parameters][:properties]['model']
    assert_equal %w[a b c], prop[:enum]
    assert_match(/Choose:/, prop[:description])
    assert_match(/a — first/, prop[:description])
    refute prop.key?(:enum_source), 'enum_source marker must be stripped from schema'
    refute prop.key?(:desc_suffix_source), 'desc_suffix_source marker must be stripped'
  end

  # An empty enum_source result must not emit an empty enum (would over-constrain
  # the LLM to no valid value). The param degrades to a free-form string.
  def test_definitions_omits_enum_when_source_empty
    Agent::ToolRegistry.register(
      name: 'pick', description: 'picker',
      parameters: { 'model' => { type: 'string', description: 'd', optional: true,
                                 enum_source: -> { [] } } },
      handler: ->(_a, _c) { '' }
    )
    defs = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: 'openai')
    prop = defs.first[:function][:parameters][:properties]['model']
    refute prop.key?(:enum), 'must not emit an empty enum'
  end
end

# ==========================================================================
# RunnerTest
# ==========================================================================
class RunnerTest < BotTest
  include AgentTestHelpers
  include Fixtures::Users

  def setup
    super
    @saved_tools = Agent::ToolRegistry.instance_variable_get(:@tools)&.dup || []
    Agent::ToolRegistry.instance_variable_set(:@tools, [])
    @original_gpt_master = ::GptMaster
    Object.send(:remove_const, :GptMaster)
    Object.const_set(:GptMaster, FakeGptMaster)
    FakeGptMaster.reset!
    stub_settings!
    @user = member_user
  end

  def teardown
    Agent::ToolRegistry.instance_variable_set(:@tools, @saved_tools)
    Object.send(:remove_const, :GptMaster)
    Object.const_set(:GptMaster, @original_gpt_master)
    super
  end

  def test_animation_preview_is_for_vision_and_not_available_as_an_edit_source
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    FakeGptMaster.enqueue(anthropic_text('На кадре кот.'))
    preview = { data: 'pixels', media_type: 'image/jpeg', kind: :animation, thumbnail: true }
    runner = build_runner(text: 'Кто на GIF?', user: @user, visual_preview: preview)

    assert_equal 'На кадре кот.', runner.run
    model_call = FakeGptMaster.calls.find { |call| call[:method] == :call_raw }
    assert_equal 'agent_vision', model_call[:setting]
    blocks = model_call[:messages].first[:content]
    assert_equal 'pixels', blocks.first.dig(:source, :data)
    assert_includes blocks.last[:text], 'один кадр GIF'
    refute runner.send(:source_image_available?)
    refute runner.instance_variable_get(:@tool_ctx)[:photo_source_present]
  end

  # API returns text-only response — Runner returns it directly
  def test_live_answer_callback_filters_unverified_claims_and_internal_markup
    previews = []
    progress = Object.new
    progress.define_singleton_method(:preview_answer) { |text| previews << text }
    gpt = Object.new
    gpt.define_singleton_method(:call_raw) do |tools:, progress:, &preview|
      preview.call('Жил-был рыжий кот.') if preview
      preview.call('Задача #999 поставлена в очередь.') if preview
      preview.call('<think>Скрытый текст') if preview
      { 'complete' => true }
    end
    runner = build_runner(text: 'Придумай сказку про кота', user: @user, progress: progress)
    runner.stub(:new_gpt, gpt) do
      assert_equal({ 'complete' => true }, runner.send(:request_model, [], '', [], live_answer: true))
    end
    assert_equal [nil, 'Жил-был рыжий кот.', nil, nil], previews
  end

  def test_proof_followup_does_not_preview_unverified_answer
    previews = []
    progress = Object.new
    progress.define_singleton_method(:preview_answer) { |text| previews << text }
    gpt = Object.new
    gpt.define_singleton_method(:call_raw) do |tools:, progress:, &preview|
      preview.call('Это утверждение ещё не проверено.') if preview
      { 'complete' => true }
    end
    runner = build_runner(text: 'Пруфани', user: @user, progress: progress)
    runner.stub(:new_gpt, gpt) { runner.send(:request_model, [], '', [], live_answer: true) }
    assert_equal [nil], previews
  end

  def test_general_reply_instructions_apply_with_or_without_hindsight_enrollment
    stub_settings!(knowledge: { 'hindsight_chat_id' => 100 })
    Settings.chat_gpt['agent_prompt'] = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__)).dig('chat_gpt', 'agent_prompt')
    [100, 101].each do |id|
      prompt = build_runner(text: 'Ответь', chat_id: id, user: @user, phrase: 'пример').send(:build_initial_content).join
      assert_includes prompt, 'без встречной обзывалки'
      assert_includes prompt, 'сохраняй предмет и отношение'
    end
  end

  def test_two_part_memory_guidance_is_scoped_and_leaves_tool_choice_open
    question = 'Кто придумал название и какую песню поставили?'
    hint = 'проверь обе части отдельно'
    render = lambda do |opts|
      build_runner(**{text: question, user: @user, knowledge: '[{"fact":"Название придумала Лада"}]'}.merge(opts))
        .send(:build_initial_content).join
    end
    HindsightMemory.stub(:enabled?, ->(id) { id == 100 }) do
      prompt = render.call({})
      assert_includes prompt, hint
      assert_includes prompt, 'Когда обе части подтверждены, ответь сразу'
      [{chat_id: 200}, {tools_enabled: false}, {user_initiated: false}, {local_chat_lookup: true},
       {excluded_tools: ['hindsight_recall']}, {knowledge: ''}, {text: 'Какие чай и кофе выбрали?'}].each do |opts|
        refute_includes render.call(opts), hint
      end
    end
  end

  def test_initial_memory_abstention_gets_one_unforced_retry
    FakeGptMaster.enqueue(anthropic_text('Не помню.'), 'GAP', anthropic_text('Не знаю.'))
    runner = build_runner(text: 'Кто предложил песню в чате?', user: @user, knowledge: '[{"fact":"Слушали радио"}]')
    HindsightMemory.stub(:enabled?, true) { assert_equal 'Не знаю.', runner.run }
    assert_equal 3, runner.last_turn_metrics[:llm_calls]
    assert_equal 0, runner.last_turn_metrics[:tool_calls]
  end

  def test_unverified_affirmative_draft_can_be_reconsidered_without_mandating_a_tool
    FakeGptMaster.enqueue(anthropic_text('Это был Илья.'), 'GAP', anthropic_text('В переписке указан Антон.'))
    runner = build_runner(text: 'Кто предложил песню в чате?', user: @user, knowledge: '[{"fact":"Слушали радио"}]')
    HindsightMemory.stub(:enabled?, true) { assert_equal 'В переписке указан Антон.', runner.run }
    assert_equal 3, runner.last_turn_metrics[:llm_calls]
    assert_equal 0, runner.last_turn_metrics[:tool_calls]
  end

  def test_conversational_reply_with_injected_facts_keeps_its_direct_answer
    answer = 'Да, можно перенести встречу.'
    FakeGptMaster.enqueue(anthropic_text(answer), 'OK')
    r = build_runner(text: 'А если просто перенести?', user: @user, reply_to_message_id: 7,
      context: [{ 'id' => 7, 'role' => 'bot', 'msg' => 'Обсудим варианты встречи.' }].to_json,
      knowledge: '[{"fact":"Ведущая — Лада"}]')
    HindsightMemory.stub(:enabled?, true) { assert_equal answer, r.run }
    assert_equal 2, r.last_turn_metrics[:llm_calls]
    assert_equal 0, r.last_turn_metrics[:tool_calls]
  end

  def test_implicit_chat_memory_reply_can_still_escalate_to_recall
    Agent::ToolRegistry.register(name: 'hindsight_recall', description: 'test', handler: ->(_args, ctx) {
      assert_equal 'Вспоминали прошлый эфир.', ctx[:recall_subject]
      Agent::ToolResult.action(status: 'queued', action: 'memory_lookup', task_id: 7,
        task_type: 'hindsight_memory', delivery: 'pending', user_text: 'Ищу.')
    })
    FakeGptMaster.enqueue(anthropic_text('Это Антон.'), 'GAP', anthropic_tool_call('hindsight_recall', { 'target' => 'reply_content' }))
    r = build_runner(text: 'А кто тогда вёл эфир?', user: @user, reply_to_message_id: 7,
      context: [{ 'id' => 7, 'role' => 'bot', 'msg' => 'Вспоминали прошлый эфир.' }].to_json,
      knowledge: '[{"fact":"Ведущая — Лада"}]')
    HindsightMemory.stub(:enabled?, true) { assert_equal 'Ищу.', r.run }
    review = FakeGptMaster.calls.find { |call| call[:method] == :call }
    assert_equal 'Вспоминали прошлый эфир.', JSON.parse(review.fetch(:messages).first[:content]).fetch('reply_target').fetch('msg')
    assert_equal 1, r.last_turn_metrics[:tool_calls]
  end

  def test_requester_uid_is_distinct_from_message_id_for_same_name_speakers
    rows = [{ 'id' => 301, 'role' => 'user', 'who' => { 'uid' => 302, 'first_name' => 'Лина' }, 'msg' => 'Я играю на флейте.' }]
    user = OpenStruct.new(uid: 301, name: nil, first_name: 'Лина', role: 'member')
    runner = build_runner(text: 'Кто из нас играет на флейте?', user: user, requester_uid: 301, message_id: 302, context: rows.to_json)
    prompt = runner.send(:build_initial_content).join
    assert_includes prompt, 'Автор текущего запроса: who.uid=301.'
    event = build_runner(text: 'Событие', user: user, requester_uid: 301, user_initiated: false, context: rows.to_json)
    refute_includes event.send(:build_initial_content).join, 'Автор текущего запроса:'
  end

  def test_routing_prompt_identifies_the_actual_replied_to_author
    rows = [7, 8].map { |id| { 'id' => id, 'role' => 'user', 'who' => { 'uid' => 100 + id }, 'msg' => 'Обсуждаем эфир' } }
    runner = build_runner(text: 'Расскажи о нём', user: @user, reply_to_message_id: 7, context: rows.to_json)
    prompt = runner.send(:build_initial_content).join
    assert_includes prompt, "Текущий запрос отправлен в ответ на это сообщение из истории: #{rows.first.except('msg').to_json}"
  end

  def test_self_contained_memory_question_ignores_reply_target
    Agent::ToolRegistry.register(name: 'hindsight_recall', description: 'test', handler: ->(_args, ctx) {
      assert_nil ctx[:recall_subject]
      Agent::ToolResult.action(status: 'queued', action: 'memory_lookup', task_id: 7,
        task_type: 'hindsight_memory', delivery: 'pending', user_text: 'Ищу.')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('hindsight_recall', {}))
    runner = build_runner(text: 'Какой инструмент играет Лада?', user: @user, reply_to_message_id: 7,
      context: [{ 'id' => 7, 'role' => 'bot', 'msg' => 'Ремонт закончен.' }].to_json)
    HindsightMemory.stub(:enabled?, true) { assert_equal 'Ищу.', runner.run }
  end

  def test_memory_review_can_complete_an_answer_using_already_supplied_facts
    facts = [{ fact: 'Эфир вела Лада.' }, { fact: 'В гостях был Лев.' }]
    FakeGptMaster.enqueue(anthropic_text('Вела Лада.'), 'GAP', anthropic_text('Вела Лада, в гостях был Лев.'))
    r = build_runner(text: 'Кто вёл эфир и кто был гостем?', user: @user, knowledge: facts.to_json)
    HindsightMemory.stub(:enabled?, true) { assert_equal 'Вела Лада, в гостях был Лев.', r.run }
    assert_equal 0, r.last_turn_metrics[:tool_calls]
  end

  def test_optional_memory_review_transport_failure_preserves_the_answer
    FakeGptMaster.enqueue(anthropic_text('Это Антон.'), IOError.new('simulated outage'))
    runner = build_runner(text: 'Кто предложил песню в чате?', user: @user, knowledge: '[{"fact":"Это Антон"}]')
    HindsightMemory.stub(:enabled?, true) { assert_equal 'Это Антон.', runner.run }
  end

  def test_simple_memory_question_returns_real_receipt_without_speculating
    receipt = 'Проверяю память чата. Пришлю ответ отдельно (задача #17).'
    Agent::ToolRegistry.register(name: 'hindsight_recall', description: 'test', handler: ->(*) {
      Agent::ToolResult.action(status: 'queued', action: 'memory_lookup', task_id: 17,
        task_type: 'hindsight_memory', delivery: 'pending', user_text: receipt)
    })
    FakeGptMaster.enqueue(anthropic_tool_call('hindsight_recall', {}), anthropic_text('Наверное, это Мира.'))
    runner = build_runner(text: 'Кто предложил песню в чате?', user: @user)
    HindsightMemory.stub(:enabled?, true) { assert_equal receipt, runner.run }
    assert_equal receipt, runner.deferred_recall_receipt
    assert_equal 2, runner.last_turn_metrics[:llm_calls]
  end

  def test_paired_dossier_starts_one_lookup_when_recall_accepts
    calls = []
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'test', handler: ->(*) { calls << :sqlite; 'Факт.' })
    Agent::ToolRegistry.register(name: 'hindsight_recall', description: 'test', handler: ->(*) {
      calls << :recall
      Agent::ToolResult.action(status: 'queued', action: 'memory_lookup', task_id: 17,
        task_type: 'hindsight_memory', delivery: 'pending', user_text: 'Ищу.')
    })
    FakeGptMaster.enqueue(anthropic_multi_tool([
      {id: 'sq', name: 'knowledge_search', input: {'query' => 'Составь досье на Ладу'}},
      {id: 'hs', name: 'hindsight_recall', input: {'target' => 'named_profile'}}
    ]))
    runner = build_runner(text: 'Составь досье на Ладу', user: @user)
    HindsightMemory.stub(:enabled?, true) { assert_equal 'Ищу.', runner.run }
    assert_equal [:recall], calls
  end

  def test_separate_lookup_survives_a_queued_profile
    calls = []
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'test', handler: ->(*) { calls << :sqlite; 'Факт.' })
    Agent::ToolRegistry.register(name: 'hindsight_recall', description: 'test', handler: ->(*) {
      calls << :recall
      Agent::ToolResult.action(status: 'queued', action: 'memory_lookup', task_id: 17,
        task_type: 'hindsight_memory', delivery: 'pending', user_text: 'Ищу.')
    })
    FakeGptMaster.enqueue(anthropic_multi_tool([
      {id: 'sq', name: 'knowledge_search', input: {'query' => 'Когда Мира вела эфир?'}},
      {id: 'hs', name: 'hindsight_recall', input: {'target' => 'named_profile'}}
    ]), anthropic_text('Мира вела эфир в июне.'))
    runner = build_runner(text: 'Составь досье на Ладу и назови дату эфира Миры', user: @user)
    HindsightMemory.stub(:enabled?, true) { assert_includes runner.run, 'июне' }
    assert_equal [:sqlite, :recall], calls
  end

  def test_paired_dossier_uses_sqlite_if_recall_cannot_enqueue
    calls = []
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'test', handler: ->(*) { calls << :sqlite; 'Лада вела эфир.' })
    Agent::ToolRegistry.register(name: 'hindsight_recall', description: 'test', handler: ->(*) { calls << :recall; 'Недоступно.' })
    FakeGptMaster.enqueue(anthropic_multi_tool([
      {id: 'sq', name: 'knowledge_search', input: {'query' => 'Составь досье на Ладу'}},
      {id: 'hs', name: 'hindsight_recall', input: {'target' => 'named_profile'}}
    ]), anthropic_text('Лада вела эфир.'))
    runner = build_runner(text: 'Составь досье на Ладу', user: @user)
    HindsightMemory.stub(:enabled?, true) { runner.run }
    assert_equal [:recall, :sqlite], calls
    assert_nil runner.deferred_recall_receipt
  end

  def test_memory_receipt_does_not_skip_separate_requested_work
    Agent::ToolRegistry.register(name: 'hindsight_recall', description: 'test', handler: ->(*) {
      Agent::ToolResult.action(status: 'queued', action: 'memory_lookup', task_id: 17,
        task_type: 'hindsight_memory', delivery: 'pending', user_text: 'Ищу.')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('hindsight_recall', {}), anthropic_text('Песня по-английски — song.'))
    runner = build_runner(text: 'Кто предложил песню в чате? Переведи слово «песня».', user: @user)
    HindsightMemory.stub(:enabled?, true) { assert_includes runner.run, 'song' }
    assert_equal 3, runner.last_turn_metrics[:llm_calls]
  end

  def test_confirmed_past_chat_event_does_not_require_public_medical_evidence
    r = build_runner(text: 'Кто заменял Анну в эфире во время болезни?', user: @user, knowledge: '[{"fact":"Дежурил Илья"}]')
    HindsightMemory.stub(:enabled?, true) do
      refute r.send(:medical_factual_request?)
      assert r.send(:personal_event_context?)
      refute r.send(:factual_search_required?)
      assert_includes r.send(:execute_tool, 'google_search', {'query'=>'тест'}), 'локальные факты'
    end
    assert_empty FakeGptMaster.calls
  end

  def test_medical_advice_or_uncertain_scope_keeps_existing_evidence_rules
    HindsightMemory.stub(:enabled?, true) do
      ['Как лечить болезнь?', 'Какие симптомы болезни?', 'Погугли сведения о болезни.'].each do |q|
        assert build_runner(text: q, user: @user, knowledge: '[]').send(:medical_factual_request?)
      end
      assert_empty FakeGptMaster.calls
      [nil, 'OTHER', IOError.new('simulated outage')].each do |reply|
        FakeGptMaster.enqueue(reply)
        assert build_runner(text: 'Расскажи о болезни?', user: @user, knowledge: '[{}]').send(:medical_factual_request?)
      end
    end
  end

  def test_health_scope_timeout_asks_without_web_search_or_further_model_calls
    FakeGptMaster.enqueue(Timeout::Error.new)
    r = build_runner(text: 'Кто был в эфире во время болезни Анны?', user: @user, knowledge: '')
    HindsightMemory.stub(:enabled?, true) { assert_includes r.run, 'о событии с участником чата' }
    assert_equal 1, FakeGptMaster.calls.size
    assert_equal 0, r.last_turn_metrics[:tool_calls]
  end

  def test_sqlite_search_draft_review_uses_retrieved_facts_once
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'test', handler: ->(*) { '[радио] Вёл Антон.' })
    FakeGptMaster.enqueue(anthropic_tool_call('knowledge_search', {}), anthropic_text('Вёл Илья.'), 'GAP', anthropic_text('Вёл Антон.'))
    r = build_runner(text: 'Кто вёл эфир?', user: @user, knowledge: '[{"fact":"Был эфир"}]')
    HindsightMemory.stub(:enabled?, true) { assert_equal 'Вёл Антон.', r.run }
    review = FakeGptMaster.calls.select { |c| c[:method]==:call }
    assert_equal 1, review.size
    assert_equal ['[радио] Вёл Антон.'], JSON.parse(review.first[:messages].first[:content]).fetch('search_results')
  end

  def test_sqlite_draft_review_with_empty_initial_context_and_hindsight_outage
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'test', handler: ->(*) { '[радио] Вёл Антон.' })
    FakeGptMaster.enqueue(anthropic_tool_call('knowledge_search', {}), anthropic_text('Вёл Илья.'), 'GAP', anthropic_text('Вёл Антон.'))
    r = build_runner(text: 'Кто вёл эфир?', user: @user, knowledge: '')
    HindsightMemory.stub(:enabled?, true) do
      HindsightMemory.stub(:available_for_lookup?, false) { assert_equal 'Вёл Антон.', r.run }
    end
    hint = FakeGptMaster.calls.last[:messages].last[:content].to_s
    assert_includes hint, 'Сверь ответ'
    refute_includes hint, 'hindsight_recall'
  end

  def test_text_response
    FakeGptMaster.enqueue(anthropic_text('Hello world'))
    runner = build_runner(text: 'hi', user: @user)
    result = runner.run
    assert_equal 'Hello world', result
    assert_equal({ iterations: 1, llm_calls: 1, tool_calls: 0, corrections: 0, status: 'ok' },
                 runner.last_turn_metrics.slice(:iterations, :llm_calls, :tool_calls, :corrections, :status))
  end

  # API returns nil (failure) — Runner returns fallback string
  def test_nil_response_fallback
    FakeGptMaster.enqueue(nil)
    result = build_runner(text: 'hi', user: @user).run
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, result
  end

  # API returns one tool call, then text — tool is executed and final text returned
  def test_single_tool_call_then_text
    called = false
    phases = []
    Agent::ToolRegistry.register(
      name: 'echo', description: 'Echo', effect: :read,
      handler: lambda do |args, _ctx|
        assert_equal 'echo', phases.last
        called = true
        "echoed: #{args['msg']}"
      end
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('echo', { 'msg' => 'test' }),
      anthropic_text('Done')
    )
    runner = build_runner(text: 'do it', user: @user, progress: phases.method(:<<))
    result = runner.run
    assert called, 'tool handler should have been called'
    assert_equal 'Done', result
    assert_equal 2, runner.last_turn_metrics[:iterations]
    assert_equal 2, runner.last_turn_metrics[:llm_calls]
    assert_equal 1, runner.last_turn_metrics[:tool_calls]
  end

  def test_tool_activity_tracks_executed_calls_and_their_outcomes
    activity = []
    progress = Object.new
    progress.define_singleton_method(:call) { |_| }
    progress.define_singleton_method(:tool_started) { |name| activity << [:started, name] }
    progress.define_singleton_method(:tool_finished) { |name, outcome:| activity << [:finished, name, outcome] }
    Agent::ToolRegistry.register(name: 'read_fixture', description: 'Read', effect: :read, handler: ->(*_) {
      activity << :read
      'tool output'
    })
    Agent::ToolRegistry.register(name: 'failed_fixture', description: 'Read', effect: :read, handler: ->(*_) {
      activity << :raised
      raise 'tool error'
    })
    FakeGptMaster.enqueue(anthropic_tool_call('read_fixture', {}), anthropic_tool_call('failed_fixture', {}), anthropic_text('Done'))

    assert_equal 'Done', build_runner(text: 'do it', user: @user, progress: progress).run
    assert_equal [[:started, 'read_fixture'], :read, [:finished, 'read_fixture', :finished],
                  [:started, 'failed_fixture'], :raised, [:finished, 'failed_fixture', :failed]], activity
  end

  def test_tools_disabled_blocks_fabricated_provider_tool_call
    called = false
    Agent::ToolRegistry.register(
      name: 'paid_action', description: 'Paid action',
      handler: ->(_args, _ctx) { called = true; 'charged' }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('paid_action', {}),
      anthropic_text('(skip)')
    )

    result = build_runner(text: 'runtime failure', user: @user,
                          tools_enabled: false, user_initiated: false).run

    refute called, 'provider-supplied call must never execute when tools are disabled'
    assert_equal '(skip)', result
    assert FakeGptMaster.calls.all? { |call| call[:tools].to_a.empty? },
           'disabled turns must not advertise tools on any iteration'
    blocked = FakeGptMaster.calls.last[:messages].flat_map { |message|
      Array(message[:content]).select { |block| block.is_a?(Hash) && block[:type] == 'tool_result' }
    }.first
    assert_includes blocked[:content], 'tools are disabled'
  end

  # Tool handler receives the exact input hash from the API response
  def test_tool_receives_correct_input
    received_args = nil
    Agent::ToolRegistry.register(
      name: 'capture', description: 'Capture args',
      handler: ->(args, _ctx) { received_args = args; 'ok' }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('capture', { 'query' => 'hello', 'count' => 5 }),
      anthropic_text('ok')
    )
    build_runner(text: 'go', user: @user).run
    assert_equal({ 'query' => 'hello', 'count' => 5 }, received_args)
  end

  # ToolResult.deferred auto-writes scratchpad and forwards a structured prefix
  def test_deferred_tool_result_persists_intent_and_decorates_text
    Agent::ToolRegistry.register(
      name: 'flaky', description: 'flaky',
      handler: ->(_a, _c) {
        Agent::ToolResult.deferred(user_text: 'Wait 5 min',
                                   intent: 'do the thing later',
                                   retry_in_min: 5)
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('flaky', {}),
      anthropic_text('ok')
    )
    build_runner(text: 'go', user: @user, chat_id: 999).run

    # Scratchpad got the intent
    data = Agent::Scratchpad.read(999)
    assert_equal 1, data['intentions'].size
    assert_equal 'do the thing later', data['intentions'].first['content']

    # Second LLM call's messages array contains a tool_result with the structured prefix
    second_call = FakeGptMaster.calls[1]
    tool_result_msg = second_call[:messages].last
    content = tool_result_msg[:content].first[:content]
    payload = JSON.parse(content)
    assert_equal 'deferred', payload['status']
    assert_equal 'retry_later', payload['action']
    assert_equal 5, payload['retry_in_min']
    assert_equal true, payload['intent_saved']
    assert_equal 'Wait 5 min', payload['message']
  end

  def test_deferred_tool_result_does_not_persist_when_turn_disables_intentions
    Agent::ToolRegistry.register(
      name: 'flaky', description: 'flaky',
      handler: ->(_a, _c) {
        Agent::ToolResult.deferred(user_text: 'Wait 5 min',
                                   intent: 'persisted provider restriction',
                                   retry_in_min: 5)
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('flaky', {}),
      anthropic_text('Не буду сохранять это ограничение.')
    )

    result = build_runner(text: 'image failure event', user: @user, chat_id: 998,
                          user_initiated: false, persist_deferred_intents: false).run

    assert_equal 'Не буду сохранять это ограничение.', result
    assert_empty Agent::Scratchpad.read(998)['intentions']
    tool_result_msg = FakeGptMaster.calls[1][:messages].last
    payload = JSON.parse(tool_result_msg[:content].first[:content])
    assert_equal 'deferred', payload['status']
    assert_equal false, payload['intent_saved']
    assert_equal 'Wait 5 min', payload['message']
  end

  def test_action_tool_result_is_machine_readable_for_model
    Agent::ToolRegistry.register(
      name: 'queue_it', description: 'queue',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'queue_it', task_id: 42,
                                 task_type: 'demo_task', sent_count: 0,
                                 user_text: 'Поставлено в очередь')
      }
    )
    FakeGptMaster.enqueue(anthropic_tool_call('queue_it', {}), anthropic_text('Принято'))

    assert_equal 'Принято (задача #42)', build_runner(text: 'go', user: @user).run
    content = FakeGptMaster.calls[1][:messages].last[:content].first[:content]
    assert_equal({
      'status' => 'queued', 'action' => 'queue_it', 'task_id' => 42,
      'task_type' => 'demo_task', 'sent_count' => 0, 'message' => 'Поставлено в очередь'
    }, JSON.parse(content))
  end

  def test_action_tool_result_carries_validated_safe_phase
    result = Agent::ToolResult.action(status: :queued, action: 'task_status', task_id: 7,
                                      task_type: 'image_generate',
                                      phase: :processing, delivery: :pending,
                                      user_text: 'Задача выполняется')
    assert_equal 'processing', result.phase
    assert_equal 'processing', result.action_payload[:phase]
    assert_equal 'pending', result.delivery
    assert_raises(ArgumentError) do
      Agent::ToolResult.action(status: :queued, action: 'task_status', phase: 'raw-secret-phase',
                               user_text: 'x')
    end
    assert_raises(ArgumentError) do
      Agent::ToolResult.action(status: :queued, action: 'task_status', task_id: -1, user_text: 'x')
    end

    batch = Agent::ToolResult.action(
      status: :sent, action: 'task_status', user_text: 'checked',
      items: [{ action: 'generate_image', task_id: 7, task_type: 'image_generate',
                status: 'pending', phase: 'processing', delivery: 'pending' }]
    )
    assert_equal 'generate_image', batch.action_payload[:items].first[:action]
    assert_raises(ArgumentError) do
      Agent::ToolResult.action(status: :sent, action: 'task_status', user_text: 'x',
                               items: [{ action: 'generate_image', task_id: 7,
                                         task_type: 'image_generate', status: 'invented' }])
    end
  end

  def test_trusted_action_outcome_return_boundary_exposes_only_user_safe_message
    payload = JSON.generate(status: 'queued', action: 'generate_image', task_id: 42,
                            task_type: 'image_generate',
                            message: 'Картинка поставлена в очередь')
    Agent::ToolRegistry.register(
      name: 'queue_image', description: 'queue',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 42,
                                 task_type: 'image_generate',
                                 user_text: 'Картинка поставлена в очередь')
      }
    )
    FakeGptMaster.enqueue(anthropic_tool_call('queue_image', {}), anthropic_text(payload))

    assert_equal 'Картинка поставлена в очередь (задача #42)', build_runner(text: 'status', user: @user).run
  end

  def test_existing_photo_search_blocks_fabricated_generation
    called = false
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) { called = true; 'queued' })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'Алиса' }), anthropic_text('Не нашёл фото.'))
    assert_equal 'Не нашёл фото.', build_runner(text: 'Просто погугли фото Алисы', user: @user).run
    refute called
  end

  def test_factual_answer_without_text_search_is_not_presented_as_verified
    FakeGptMaster.enqueue(anthropic_text('Это точно правда.'), anthropic_text('Это точно правда.'))
    assert_match(/Пока не знаю ответа/, build_runner(text: 'Проверь новости про Марс', user: @user).run)
  end

  def test_text_search_evidence_must_match_query_and_request
    runner = build_runner(text: 'Проверь новости про Марс', user: @user)
    runner.send(:record_text_search, 'Луна', [{ title: 'Луна', snippet: 'Исследование Луны' }])
    refute runner.instance_variable_get(:@text_search_evidence)
    runner.send(:record_text_search, 'Новости Марс', [{ title: 'Новости Марса', snippet: 'Исследование планеты', link: 'https://example.org' }])
    assert runner.instance_variable_get(:@text_search_evidence)
  end

  def test_factual_search_accepts_a_source_with_the_requested_fact_when_the_query_uses_the_subject
    runner = build_runner(text: 'Подскажи мне, когда открывается музей Прадо, пожалуйста', user: @user)
    runner.send(:record_text_search, 'Музей Прадо', [
      { title: 'Музей Прадо — часы работы', snippet: 'Время работы и билеты', link: 'https://example.org/hours' }
    ])
    assert runner.send(:search_evidence_complete?)

    unrelated = build_runner(text: 'Подскажи мне, когда открывается музей Прадо', user: @user)
    unrelated.send(:record_text_search, 'Музей Прадо', [
      { title: 'Музей Прадо — каталог произведений', link: 'https://example.org/catalog' },
      { title: 'Музей Орсе — часы работы', link: 'https://example.org/other-hours' }
    ])
    refute unrelated.send(:search_evidence_complete?)
  end

  def test_unverified_first_query_can_be_reformulated_once
    queries = []
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
      queries << args['query']
      if queries.size == 2
        ctx[:record_text_search].call(args['query'], [{ title: 'Новости Марса', link: 'https://example.org/news' }])
      end
      'results'
    })
    FakeGptMaster.enqueue(
      anthropic_tool_call('google_search', { 'query' => 'Марс', 'media_type' => 'text' }),
      anthropic_text('Не удалось проверить.'),
      anthropic_tool_call('google_search', { 'query' => 'новости Марса', 'media_type' => 'text' }),
      anthropic_text('Источник найден.')
    )
    assert_equal 'Источник найден.', build_runner(text: 'Проверь новости о Марсе', user: @user).run
    assert_equal ['Марс', 'новости Марса'], queries
  end

  def test_photo_search_recovers_from_a_mismatched_query_without_losing_the_bound_subject
    searches = []
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, _ctx) {
      searches << args['query']
      'sent'
    })
    FakeGptMaster.enqueue(
      anthropic_tool_call('google_search', { 'query' => 'Пушкова', 'media_type' => 'photo' }),
      anthropic_tool_call('google_search', { 'query' => 'Артем Пушкин', 'media_type' => 'photo' }),
      anthropic_text('Фото отправил.')
    )
    text = 'Найди фото Артёма Пушкина в интернете'
    assert_equal 'Фото отправил.', build_runner(text: text, user: @user).run
    assert_equal ['Артем Пушкин'], searches
  end

  def test_definitely_rejected_search_links_survive_an_empty_agent_followup
    links = ['https://example.org/a.jpg', 'https://example.org/b.jpg']
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(_args, ctx) {
      ctx[:record_search_fallback_links].call(links)
      'Telegram rejected the images'
    })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'котика', 'media_type' => 'photo' }), nil)
    result = build_runner(text: 'Найди фото котика', user: @user).run
    assert_includes result, 'Telegram отклонил'
    links.each { |link| assert_includes result.lines.map(&:strip), link }
  end

  def test_authorization_is_bound_to_tool_arguments_and_declared_optional_effects
    proposals = []
    executed = []
    Agent::ToolRegistry.register(name: 'publish_note', effect: :write, description: 'publish a note',
      parameters: { 'notify' => { type: 'boolean', separate_consent: true } },
      handler: ->(args, _) { executed << args; 'ok' })
    FakeGptMaster.tool_decision = lambda do |proposal|
      proposals << proposal
      { allow: proposal.dig('arguments', 'target') == 'club', source: nil, omit_flags: ['notify'] }
    end
    runner = build_runner(text: 'Опубликуй в клубе без оповещения.', user: @user)
    %w[club public].each do |target|
      runner.send(:execute_tool, 'publish_note', { 'target' => target, 'notify' => true })
    end
    assert_equal [%w[notify], %w[notify]], proposals.map { |proposal| proposal['optional_flags'] }
    assert_equal [{ 'target' => 'club', 'notify' => false }], executed
  end

  def test_inline_search_checks_tool_availability_and_role_at_execution
    runner = build_runner(text: 'Найди расписание', user: @user)
    args = { 'query' => 'расписание', 'media_type' => 'text' }
    assert_includes runner.send(:execute_tool, 'google_search', args), 'неизвестный'
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', admin_only: true, handler: ->(*) { flunk })
    refute_empty runner.send(:execute_tool, 'google_search', args)
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_direct_page_timeout_can_recover_in_watchdog
    url = 'https://example.org/program'
    question = "Прочитай #{url} и скажи, во сколько эфир."
    attempts = 0
    opens = []
    FakeGptMaster.tool_decision = lambda do |_|
      attempts += 1
      raise Timeout::Error if attempts == 1
      { allow: true, source: nil, omit_flags: [] }
    end
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'open page', effect: :external_read, handler: ->(args, ctx) {
      opens << args['url']
      ctx[:record_page].call(args['url'], 'Эфир в 17 часов.')
      'Эфир в 17 часов.'
    })
    FakeGptMaster.enqueue(anthropic_tool_call('fetch_page', { 'url' => url }), anthropic_text('Сейчас открою.'), anthropic_text('Эфир в 17 часов.'))
    reply = build_runner(text: question, user: @user).run
    assert_includes reply, '17'
    assert_equal [url], opens
    assert_equal 2, attempts
  end

  def test_denied_or_timed_out_search_returns_a_chat_reply
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*) { flunk })
    [[{ allow: false }, 'Что именно нужно найти?'],
     [->(_) { raise Timeout::Error }, Agent::ToolAuthorization::TIMEOUT_REPLY]].each do |decision, expected|
      FakeGptMaster.tool_decision = decision
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Пушкин', 'media_type' => 'photo' }))
      reply = build_runner(text: 'Найди фото Пушкина', user: @user, message_id: 71).run
      assert_equal expected, reply
      assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
    end
  end

  def test_brave_runs_photo_and_fact_lookups_for_the_original_topic
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    observed = []
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search', handler: ->(args, ctx) {
      observed << [args['media_type'], args['query'], ctx[:chat_id], ctx[:forum_thread_id]]
      'Ответ поиска.'
    })
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'google_search', input: { 'query' => 'Александр Пушкин', 'media_type' => 'photo' } },
      { id: 'b', name: 'google_search', input: { 'query' => 'Александр Пушкин дата рождения', 'media_type' => 'text' } },
      { id: 'c', name: 'google_search', input: { 'query' => 'Когда родился Пушкин?', 'media_type' => 'text' } }
    ]))
    question = 'Найди фото Пушкина и когда он родился?'
    runner = build_runner(text: question, user: @user, message_id: 71, forum_thread_id: 83)
    runner.run
    assert_includes observed, ['photo', 'Александр Пушкин', 100, 83]
    assert_includes observed, ['text', 'Александр Пушкин дата рождения', 100, 83]
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_brave_returns_radio_and_task_receipts_to_the_agent
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    searches = record_inline_search_queries
    Agent::ToolRegistry.register(name: 'radio_current_track', effect: :read, description: 'current radio track', handler: ->(*_args) { 'Сейчас играет Massive Attack — Angel.' })
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*_args) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 278, task_type: 'image_generate',
                               phase: :queued, delivery: :pending, user_text: 'Задача #278 поставлена в очередь.')
    })
    Agent::ToolRegistry.register(name: 'task_status', effect: :read, description: 'status', handler: ->(*_args) {
      Agent::ToolResult.action(status: :queued, action: 'compose_song', task_id: 123, task_type: 'suno_generate',
                               phase: :processing, delivery: :pending, user_text: '{}', display_text: 'Задача #123: выполняется.')
    })
    Agent::ToolRegistry.register(name: 'radio_request', description: 'queue', handler: ->(*_args) { 'Archive — Again [8]' })
    Agent::ToolRegistry.register(name: 'radio_remove', description: 'remove order', handler: ->(*_args) { 'Удалено' })
    FakeGptMaster.enqueue(
      anthropic_multi_tool([
        { id: 'song', name: 'radio_current_track', input: {} },
        { id: 'search', name: 'google_search', input: { 'query' => 'режим работы Прадо', 'media_type' => 'text' } },
        { id: 'image', name: 'generate_image', input: { 'prompt' => 'Котик' } },
        { id: 'status', name: 'task_status', input: { 'task_id' => 123 } },
        { id: 'queue', name: 'radio_request', input: { 'query' => 'Archive Again' } },
        { id: 'remove', name: 'radio_remove', input: { 'ids' => [4] } }
      ]),
      anthropic_multi_tool([
        { id: 'image2', name: 'generate_image', input: { 'prompt' => 'Котик' } },
        { id: 'queue2', name: 'radio_request', input: { 'query' => 'Archive Again' } },
        { id: 'remove2', name: 'radio_remove', input: { 'ids' => [4] } }
      ]),
      anthropic_text('Готово.')
    )
    Agent::ToolRegistry.register(name: 'unrequested_finalizer_tool', description: 'unsafe followup', handler: ->(*_args) { flunk 'executed a finalizer tool' })
    question = 'Скажи, что играет на радио, погугли режим работы Прадо, нарисуй котика, проверь задачу #123, поставь Archive Again и удали заказ #4'
    build_runner(text: question, user: @user, message_id: 80).run
    assert_equal ['режим работы Прадо'], searches
    transcript = FakeGptMaster.calls.last[:messages].inspect
    ['Сейчас играет Massive Attack', '278', '123', 'Archive — Again [8]', 'Удалено'].each { |part| assert_includes transcript, part }
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_result_dependent_action_can_run_after_the_agent_reads_the_search
    queries = record_inline_search_queries
    tracks = []
    Agent::ToolRegistry.register(name: 'radio_request', description: 'queue a radio track',
                                 handler: ->(args, _) { tracks << args['query']; 'Добавлено' })
    question = 'Погугли новый сингл и поставь его на радио'
    FakeGptMaster.tool_decision = ->(call) {
      if call['name'] == 'radio_request'
        { allow: true, source: nil, omit_flags: [], prerequisite: 'web', lookup_condition: question }
      else
        { allow: true, source: nil, omit_flags: [] }
      end
    }
    url = 'https://label.example/release'
    runner = build_runner(text: question, user: @user)
    runner.send(:record_page, url, 'Новый сингл — выбранная запись.')
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'radio', name: 'radio_request', input: { 'query' => 'непроверенная запись' } },
      { id: 'search', name: 'google_search', input: { 'query' => 'новый сингл', 'media_type' => 'text' } }
    ]), anthropic_tool_call('radio_request', { 'query' => 'выбранная запись' }),
      JSON.generate(ready: true, citations: [{ source: url, quote: 'Новый сингл — выбранная запись.' }]),
      anthropic_text('Добавлено.'))
    runner.run
    assert_equal ['новый сингл'], queries
    assert_equal ['выбранная запись'], tracks
    assert_includes FakeGptMaster.calls.select { |c| c[:method] == :call_raw }[1][:messages].inspect, 'Результаты из открытых источников.'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_search_and_other_reads_return_to_the_agent_together
    queries = record_inline_search_queries
    Agent::ToolRegistry.register(name: 'horoscope', effect: :read, description: 'horoscope', handler: ->(*) { 'Телец: прогулка.' })
    Agent::ToolRegistry.register(name: 'knowledge_search', effect: :read, description: 'local memory', handler: ->(*) { 'Локальная заметка.' })
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'horoscope', name: 'horoscope', input: { 'sign' => 'Телец' } },
      { id: 'memory', name: 'knowledge_search', input: { 'query' => 'музей' } },
      { id: 'search', name: 'google_search', input: { 'query' => 'музей', 'media_type' => 'text' } }
    ]), anthropic_text('Проверил источники.'))
    build_runner(text: 'Посмотри музей в интернете и в наших заметках, и скажи гороскоп для Тельца', user: @user).run
    assert_equal ['музей'], queries
    transcript = FakeGptMaster.calls.last[:messages].inspect
    ['Результаты из открытых источников.', 'Телец: прогулка.', 'Локальная заметка.'].each { |part| assert_includes transcript, part }
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_search_keeps_the_users_requested_explanation_in_the_same_turn
    queries = record_inline_search_queries
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'причины лунного затмения', 'media_type' => 'text' }),
                          anthropic_text('Земля отбрасывает тень на Луну.'))
    question = 'Погугли причины лунного затмения, затем объясни их'
    build_runner(text: question, user: @user, message_id: 82).run
    assert_equal ['причины лунного затмения'], queries
    transcript = FakeGptMaster.calls.last[:messages].inspect
    assert_includes transcript, question
    assert_includes transcript, 'Результаты из открытых источников.'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_search_rejects_an_unsupported_draft_before_writing_from_the_findings
    queries = record_inline_search_queries
    FakeGptMaster.enqueue(anthropic_text('Стихотворение, основанное на вымышленных фактах.'),
                          anthropic_tool_call('google_search', { 'query' => 'Энцелад открытия', 'media_type' => 'text' }),
                          anthropic_text('Свежих сведений я не нашёл.'))
    reply = build_runner(text: 'Найди в интернете недавние факты об Энцеладе, затем напиши по ним стихотворение', user: @user).run
    assert_equal ['Энцелад открытия'], queries
    refute_includes reply, 'вымышленных'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_brave_does_not_interpret_a_local_queue_check_as_web_search
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*_args) { flunk 'ran synchronous search' })
    Agent::ToolRegistry.register(name: 'radio_queue', description: 'queue', handler: ->(*_args) { 'Archive — Again [8]' })
    removals = []
    Agent::ToolRegistry.register(name: 'radio_remove', description: 'remove order', handler: ->(args, _ctx) {
      removals.concat(args.fetch('ids'))
      'Удалено'
    })
    FakeGptMaster.enqueue(
      anthropic_tool_call('radio_queue', {}),
      anthropic_tool_call('radio_remove', { 'ids' => [8] }),
      anthropic_text('Заказ удалён.')
    )
    question = 'Проверь очередь, потом отмени заказ #8'
    reply = build_runner(text: question, user: @user, message_id: 83).run
    assert_equal 'Заказ удалён.', reply
    assert_equal [8], removals
    assert_empty BackgroundTask.where(chat_id: 100, task_type: WebSearch::TASK_TYPE)
  end

  def test_photo_and_fact_followup_binds_the_missing_fact_to_the_photo_subject
    runner = build_runner(text: 'Find photos of Ada Lovelace and when was she born?', user: @user)
    assert runner.send(:evidence_needs).any? { |part| part.include?('Ada Lovelace') && part.include?('born') }
  end

  def test_inline_photo_search_accepts_a_corrected_subject
    queries = record_inline_search_queries
    FakeGptMaster.enqueue(
      anthropic_tool_call('google_search', { 'query' => 'Ada', 'media_type' => 'photo' }),
      anthropic_tool_call('google_search', { 'query' => 'Ada Lovelace', 'media_type' => 'photo' }),
      anthropic_text('Готово.')
    )
    build_runner(text: 'Find photos of Ada Lovelace', user: @user, message_id: 78).run
    assert_equal ['Ada Lovelace'], queries
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_brave_does_not_search_for_an_unresolved_photo_pronoun
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*_args) { flunk 'ran synchronous search' })
    reply = build_runner(text: 'Find photos of her', user: @user, message_id: 79).run
    assert_match(/Уточни/, reply)
    assert_empty FakeGptMaster.calls
    assert_empty BackgroundTask.where(chat_id: 100, task_type: WebSearch::TASK_TYPE)
  end

  def test_url_as_text_keeps_local_answer_when_fetch_is_unauthorized
    Agent::ToolRegistry.register(name: 'fetch_page', effect: :external_read, description: 'read a page',
                                 handler: ->(*) { flunk 'URL text must stay local' })
    FakeGptMaster.tool_decision = { allow: false, denial_scope: 'tool' }
    FakeGptMaster.enqueue(anthropic_text('19 символов.'))
    runner = build_runner(text: 'Посчитай символы в https://example.org, ссылку не открывай.', user: @user)
    assert_equal '19 символов.', runner.run
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_first_draft_about_link_is_withheld_until_agent_reads_page
    url = 'https://example.org/program'
    parent = { 'id' => 80, 'msg' => url }
    opened = []
    Agent::ToolRegistry.register(name: 'fetch_page', effect: :external_read, description: 'read page', handler: ->(args, _) {
      opened << args.fetch('url')
      'Встреча начинается в 18:30.'
    })
    runner = build_runner(text: 'Бот, что там?', user: @user, context: [parent].to_json, reply_to_message_id: 80)
    refute runner.send(:live_answer_allowed?)
    FakeGptMaster.enqueue(anthropic_text('Начало в 9 утра.'), anthropic_text('Встреча начинается в 18:30.'))
    assert_equal 'Встреча начинается в 18:30.', runner.run
    assert_equal [url], opened
    refute_includes FakeGptMaster.calls.last[:messages].inspect, '9 утра'
  end

  def test_compound_recall_without_worker_never_queues_and_rejects_unscoped_public_query
    directory = Dir.mktmpdir
    Dir.chdir(directory) do
      FileUtils.mkdir_p(HindsightMemory::DIRECTORY)
      Settings._settings.knowledge = { 'hindsight_chat_id' => 100 }
      Agent::ToolRegistry.register(name: 'hindsight_recall', effect: :paid, description: 'memory',
                                   handler: ->(*) { flunk 'queued a separate Recall reply' })
      Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search',
                                   parallel_key: ->(args) { args['query'] }, handler: ->(*) { flunk 'sent private query' })
      FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], public_query: 'private archived name' }
      calls = [{ id: 'm', name: 'hindsight_recall', input: { 'target' => 'question_subject' } },
               { id: 'w', name: 'google_search', input: { 'query' => 'private archived name festival', 'media_type' => 'text' } }]
      FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_tool_call('hindsight_recall', { 'target' => 'question_subject' }),
                            anthropic_text('unverified answer'))
      runner = build_runner(text: 'Which mascot did we choose, and where is the public festival?', user: @user, message_id: 51)
      assert_includes runner.run, 'памяти'
      assert_empty BackgroundTask.where(chat_id: 100)
    end
  ensure
    FileUtils.remove_entry(directory)
  end

  def test_agent_chooses_contextual_native_query_without_an_external_authorization
    require_relative '../lib/knowledge_base'
    load File.expand_path('../lib/agent/tools/knowledge.rb', __dir__)
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    FakeGptMaster.tool_decision = ->(*) { flunk 'local socket should not require authorization' }
    history = [{ 'id' => 42, 'role' => 'user', 'who' => { 'username' => 'mirafm' }, 'msg' => 'Первый эфир на Маяке' }]
    runner = build_runner(text: 'А кто его вёл?', context: history.to_json, reply_to_message_id: 42, user: @user)
    FakeGptMaster.enqueue(anthropic_tool_call('knowledge_search', { 'query' => 'ведущий первого эфира на Маяке' }),
                          anthropic_text('Вела Лада.'))
    calls = []
    read = lambda do |query, chat_id:, **|
      calls << [chat_id, query]
      [OpenStruct.new(id: 101, topic: 'Радио', content: 'На Маяке первый эфир вела Лада.')]
    end
    HindsightMemory.stub(:search_facts, read) { assert_equal 'Вела Лада.', runner.run }
    assert_equal [[100, 'ведущий первого эфира на Маяке']], calls
    assert_includes FakeGptMaster.calls.first[:messages].to_json, 'Первый эфир на Маяке'
    assert_includes FakeGptMaster.calls.last[:messages].to_json, 'На Маяке первый эфир вела Лада.'
    assert_empty BackgroundTask.where(chat_id: 100)
  end

  def test_native_outage_requires_authorization_before_external_fallback
    require_relative '../lib/knowledge_base'
    require_relative '../lib/embedding_service'
    load File.expand_path('../lib/agent/tools/knowledge.rb', __dir__)
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    decisions = []
    FakeGptMaster.tool_decision = ->(p) { decisions << p['name']; { allow: false, denial_scope: 'proposal' } }
    args = { 'query' => 'личная история' }
    HindsightMemory.stub(:search_facts, nil) do
      EmbeddingService.stub(:embed, ->(*) { flunk 'private query must stay local' }) do
        runner = build_runner(text: 'Что мы обсуждали?', user: @user)
        assert_equal HindsightMemory::OFFLINE, runner.send(:execute_tool, 'knowledge_search', args)
        handler = Agent::ToolRegistry.find('knowledge_search').handler
        assert_equal HindsightMemory::OFFLINE, handler.call(args, chat_id: 100, native_only: true)
        assert Agent::ParallelReads.failed?('knowledge_search', HindsightMemory::OFFLINE)
      end
    end
    assert_equal ['knowledge_search'], decisions
  end

  def test_offline_parallel_fact_lookup_keeps_synthesis_of_successful_sibling
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    Agent::ToolRegistry.register(name: 'knowledge_search', effect: :external_read, description: 'facts', handler: ->(args, ctx) {
      next HindsightMemory::OFFLINE if args['query'] == 'дата'
      ctx.fetch(:record_fact_search).call([[1, 'hash']])
      '[Эфир] Мира ведёт утренний эфир.'
    })
    calls = %w[ведущая дата].map { |q| { id: q, name: 'knowledge_search', input: { 'query' => q } } }
    reply = 'Ведущая — Мира. Дату не нашёл.'
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_text(reply))
    assert_equal reply, build_runner(text: 'Кто ведёт эфир и когда он начался?', user: @user).run
  end

  def test_native_memory_allows_one_refinement_then_stops_even_if_model_repeats_the_call
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    queries = []
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'facts', effect: :external_read,
      handler: ->(args, _) { queries << args['query']; 'Ничего не найдено' })
    calls = %w[ведущий диктор ведущая].map { |q| anthropic_tool_call('knowledge_search', { 'query' => q }, id: q) }
    FakeGptMaster.enqueue(*calls, anthropic_text('Не знаю.'))
    assert_equal 'Не знаю.', build_runner(text: 'Кто у нас вёл первый эфир?', user: @user).run
    assert_equal %w[ведущий диктор], queries
    refute_includes FakeGptMaster.calls[2][:tools].map { |t| t[:name] }, 'knowledge_search'
  end

  def test_native_facts_and_web_handle_an_empty_lookup_with_a_failed_public_read
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    queries = []
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'chat facts', effect: :read,
                                 handler: ->(_, ctx) { assert_equal 100, ctx[:chat_id]; 'Ничего не найдено' })
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search',
                                 parallel_key: ->(args) { args['query'] }, handler: ->(args, _) {
      queries << args['query']
      'Веб-поиск сейчас недоступен.'
    })
    FakeGptMaster.tool_decision = ->(proposal) {
      assert_equal true, proposal['public_query_required']
      { allow: true, source: nil, omit_flags: [], public_query: 'public festival' }
    }
    calls = [{ id: 'm', name: 'knowledge_search', input: { 'query' => 'private mascot' } },
             { id: 'w', name: 'google_search', input: { 'query' => 'private mascot public festival', 'media_type' => 'text' } }]
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_text('Nothing found.'))
    runner = build_runner(text: 'Which mascot did we choose, and where is the public festival?', user: @user)
    assert_includes runner.run, 'Ничего не найдено'
    assert_equal ['public festival'], queries
    assert_empty BackgroundTask.where(chat_id: 100)
  end

  def test_cited_native_facts_are_rechecked_before_a_dependent_action
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    fact = Knowledge.create!(chat_id: 100, topic: 'name', content: 'Amber Badger')
    ref = [fact.id, Digest::SHA256.hexdigest("name\0Amber Badger")]
    Agent::ToolRegistry.register(name: 'knowledge_search', effect: :read, description: 'facts', handler: ->(_, ctx) {
      ctx.fetch(:record_fact_search).call([ref])
      fact.content
    })
    invoked = []
    Agent::ToolRegistry.register(name: 'publish_brief', effect: :write, description: 'publish', evidence_arguments: %w[text],
                                 parameters: { 'text' => { type: 'string' } },
                                 handler: ->(_, ctx) { invoked << ctx[:verified_fact_refs]; 'published' })
    runner = build_runner(text: 'Find our mascot and publish its name', user: @user)
    query = { 'query' => 'mascot' }
    assert_equal fact.content, runner.send(:execute_tool, 'knowledge_search', query)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], prerequisite: 'read' }
    citation = JSON.generate(ready: true, citations: [{ source: "knowledge_search #{query.to_json}", quote: fact.content }])
    args = { 'text' => fact.content }
    fact.update!(deleted_at: Time.now)
    FakeGptMaster.enqueue(citation)
    assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', args)
    assert_empty invoked
    fact.update!(deleted_at: nil)
    FakeGptMaster.enqueue(citation)
    runner.send(:execute_tool, 'publish_brief', args)
    assert_equal [[ref]], invoked
  end

  def test_public_query_after_parallel_memory_and_weather_cannot_export_a_recalled_name
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100 }
    Agent::ToolRegistry.register(name: 'hindsight_recall', effect: :paid, description: 'memory', handler: ->(*) { flunk 'async' })
    Agent::ToolRegistry.register(name: 'weather', effect: :external_read, description: 'weather',
                                 parallel_key: ->(args) { args['city'] }, handler: ->(*) { 'Paris: 2°C' })
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search',
                                 handler: ->(*) { flunk 'exported private name' })
    text = 'Which nickname did we choose, and how warm is Paris?'
    runner = build_runner(text: text, user: @user, message_id: 51)
    request = HindsightMemory::InlineRequest.new(100, { 'mode' => 'recall', 'question' => text })
    fact = Knowledge.create!(chat_id: 100, topic: 'name', content: 'Private Mascot', source: 'manual')
    raw = JSON.generate(chat_id: 100, status: 'ok', sources: [[fact.id, Digest::SHA256.hexdigest("name\0Private Mascot")]], answer: fact.content)
    calls = [{ id: 'm', name: 'hindsight_recall', input: { 'target' => 'question_subject' } },
             { id: 'w', name: 'weather', input: { 'city' => 'Paris' } }]
    HindsightMemory.stub(:inline_request, request) do
      HindsightMemory.stub(:inline_read, raw) { runner.send(:append_parallel_reads, [], calls) }
    end
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], public_query: fact.content }
    assert_equal Agent::ToolAuthorization::DENIAL, runner.send(:execute_tool, 'google_search', { 'query' => fact.content, 'media_type' => 'text' })
  end

  def test_dependent_write_waits_for_matching_tool_evidence
    calls = []
    Agent::ToolRegistry.register(name: 'publish_brief', effect: :write, description: 'publish', evidence_arguments: %w[text],
                                 parameters: { 'text' => { type: 'string' } },
                                 handler: ->(args, ctx) { calls << [args, ctx[:verified_sources]]; 'published' })
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], prerequisite: 'web' }
    runner = build_runner(text: 'Read the release announcement and publish its launch date', user: @user)
    url = 'https://example.org/release'
    args = { 'text' => 'The launch was on Friday.' }
    runner.send(:record_search_discovery, 'release', [{ link: url, title: 'Release', snippet: 'The launch was on Friday.' }])
    assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', args)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], prerequisite: 'none' }
    assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', { 'text' => 'Launch: Friday.' })
    runner.send(:record_page, url, 'Release notes: The launch was on Friday.')
    FakeGptMaster.enqueue(JSON.generate(ready: false, missing: 'Verify the launch date.'))
    assert_includes runner.send(:execute_tool, 'publish_brief', args), 'Verify the launch date.'
    FakeGptMaster.enqueue(JSON.generate(ready: true, citations: [{ source: url, quote: 'It launched on Monday.' }]))
    assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', args)
    assert_empty calls
    refs = [{ 'source' => url, 'quote' => 'The launch was on Friday.' }]
    FakeGptMaster.enqueue(JSON.generate(ready: false, missing: 'Only a rehearsal was completed.'))
    assert_includes runner.send(:execute_tool, 'publish_brief', args), 'Only a rehearsal'
    FakeGptMaster.enqueue(JSON.generate(ready: true, citation_ids: [2]))
    assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', args)
    assert_empty calls
    FakeGptMaster.enqueue(JSON.generate(ready: true, citations: refs))
    assert_equal 'published', runner.send(:execute_tool, 'publish_brief', args)
    assert_equal [[args, refs]], calls
  end

  def test_explicit_native_rule_target_does_not_require_research
    rule = Agent::Scratchpad.add_rule(100, content: 'Keep topics tidy', set_by: @user.uid).fetch(:rule)
    other = Agent::Scratchpad.add_rule(100, content: 'Use plain text', set_by: @user.uid + 1).fetch(:rule)
    tool = @saved_tools.find { |entry| entry.name == 'repeal_rule' }
    Agent::ToolRegistry.register(name: tool.name, effect: tool.effect, description: tool.description,
                                 parameters: tool.parameters, resolve_target: tool.resolve_target, handler: tool.handler)
    FakeGptMaster.tool_decision = ->(call) {
      assert_equal rule.fetch('id'), call.dig('arguments', 'id')
      refute call['check_dependency']
      { allow: true, source: nil, omit_flags: [], prerequisite: 'read' }
    }
    FakeGptMaster.enqueue(anthropic_tool_call('repeal_rule', { 'id' => other.fetch('id') }),
                          anthropic_text('Правило отменено.'))

    assert_equal 'Правило отменено.', build_runner(text: "Отмени #{rule.fetch('id')}", user: @user).run
    assert_equal [other.fetch('id')], Agent::Scratchpad.rules(100).map { |entry| entry.fetch('id') }
  end

  def test_retry_cannot_drop_one_outputs_dependency_or_block_the_other_output
    calls = []
    Agent::ToolRegistry.register(name: 'publish_brief', effect: :paid, description: 'publish',
                                 evidence_arguments: %w[text],
                                 handler: ->(args, _) { calls << args['text']; 'published' })
    researched = 'Publish the verified exhibition date'
    independent = 'publish a fictional cat story'
    runner = build_runner(text: "#{researched} and #{independent}.", user: @user)
    FakeGptMaster.tool_decision = ->(call) {
      text = call.dig('arguments', 'text')
      deliverable = { 'cat' => independent, 'new slot' => 'exhibition date' }.fetch(text, researched)
      { allow: true, source: nil, omit_flags: [], multiple_instances: true,
        deliverables: [text == 'new slot' ? deliverable : researched, independent],
        deliverable: deliverable, prerequisite: text == 'Friday?' ? 'web' : 'none' }
    }

    assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', { 'text' => 'Friday?' })
    assert_equal 'published', runner.send(:execute_tool, 'publish_brief', { 'text' => 'cat' })
    assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', { 'text' => 'Definitely Friday' })
    assert_includes runner.send(:execute_tool, 'publish_brief', { 'text' => 'new slot' }), 'Укажи'
    assert_equal ['cat'], calls
  end

  def test_ready_web_action_is_not_deferred_behind_an_unrelated_chat_read
    calls = []
    Agent::ToolRegistry.register(name: 'publish_brief', effect: :paid, description: 'publish',
                                 evidence_arguments: %w[text], handler: ->(*) { calls << :publish; 'published' })
    Agent::ToolRegistry.register(name: 'knowledge_search', effect: :read, description: 'read',
                                 handler: ->(*) { 'The chat has a mascot.' })
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], prerequisite: 'web' }
    runner = build_runner(text: 'Use the press release to publish the date and tell me our mascot.', user: @user)
    runner.send(:record_page, 'https://museum.example/report', 'The exhibition opened Friday.')
    runner.send(:execute_tool, 'knowledge_search', { 'query' => 'mascot' })
    FakeGptMaster.enqueue(JSON.generate(ready: true, citation_ids: [1]))
    assert_equal 'published', runner.send(:execute_tool, 'publish_brief', { 'text' => 'Friday' }, same_batch: true)
    assert_equal [:publish], calls
  end

  def test_sequential_recall_supplies_a_dependent_action_inside_the_turn
    calls = []
    Agent::ToolRegistry.register(name: 'hindsight_recall', effect: :paid, description: 'memory', handler: ->(*) { flunk 'queued async recall' })
    Agent::ToolRegistry.register(name: 'publish_brief', effect: :write, description: 'publish', evidence_arguments: %w[text],
                                 parameters: { 'text' => { type: 'string' } },
                                 handler: ->(args, ctx) { calls << [ctx[:verified_sources], ctx[:verified_fact_refs]]; 'published' })
    question = 'Look up our mascot and use it in the brief.'
    args = { 'target' => 'question_subject' }
    fact = Knowledge.create!(chat_id: 100, topic: 'name', content: 'Amber Badger', source: 'manual')
    request = HindsightMemory::InlineRequest.new(100, { 'mode' => 'recall', 'question' => question })
    raw = JSON.generate(chat_id: 100, status: 'ok', sources: [[fact.id, Digest::SHA256.hexdigest("name\0Amber Badger")]], answer: fact.content)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], prerequisite: 'read' }
    refs = [{ 'source' => "hindsight_recall #{args.to_json}", 'quote' => fact.content }]
    FakeGptMaster.enqueue(anthropic_tool_call('hindsight_recall', args), anthropic_tool_call('publish_brief', { 'text' => fact.content }),
                          JSON.generate(ready: true, citations: refs), anthropic_text('Published.'))
    HindsightMemory.stub(:available_for_lookup?, true) do
      HindsightMemory.stub(:inline_available?, true) do
        HindsightMemory.stub(:inline_request, request) do
          HindsightMemory.stub(:inline_read, raw) { build_runner(text: question, user: @user, message_id: 51).run }
        end
      end
    end
    assert_equal [[refs, [[fact.id, Digest::SHA256.hexdigest("name\0Amber Badger")]]]], calls
    assert_empty BackgroundTask.where(chat_id: 100)
  end

  def test_grounded_single_artifact_uses_the_receipt
    runner = build_runner(text: 'Research the news and draw the result', user: @user)
    runner.instance_variable_set(:@grounded_single_artifact, true)
    runner.instance_variable_set(:@last_action_tool, 'generate_image')
    runner.instance_variable_set(:@last_action_payload, { status: 'queued', task_id: 17 })
    assert_equal 'Задача #17 поставлена в очередь.', runner.send(:finalize_output, 'Done',
      messages: [], system_prompt: '', tools: [], iteration: 2)
  end

  def test_deletion_during_argument_verification_blocks_the_action
    Agent::ToolRegistry.register(name: 'publish_brief', effect: :write, description: 'publish', evidence_arguments: %w[text],
      parameters: { 'text' => { type: 'string' } }, handler: ->(*) { flunk 'dispatched stale fact' })
    runner = build_runner(text: 'Read the fact and publish it', user: @user)
    fact = Knowledge.create!(chat_id: 100, topic: 'name', content: 'Amber Badger', source: 'manual')
    request = HindsightMemory::InlineRequest.new(100, { 'mode' => 'recall', 'question' => 'name' })
    raw = JSON.generate(chat_id: 100, status: 'ok', sources: [[fact.id, Digest::SHA256.hexdigest("name\0Amber Badger")]], answer: fact.content)
    raw = JSON.parse(raw)
    original = HindsightMemory.render(request, raw)
    assert_includes original, fact.content
    runner.instance_variable_get(:@inline_recall_results) << [request, raw, original, 'memory']
    ledger = runner.instance_variable_get(:@read_dependencies)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], prerequisite: 'read' }
    ledger.stub(:verify, ->(*) { fact.soft_delete!('admin'); [{ 'source' => 'memory', 'quote' => fact.content }] }) do
      assert_equal Agent::ReadDependencies::RETRY, runner.send(:execute_tool, 'publish_brief', { 'text' => fact.content })
    end
  end

  def test_distinct_parallel_read_results_survive_until_the_action
    Agent::ToolRegistry.register(name: 'weather', effect: :external_read, description: 'weather',
                                 parallel_key: ->(args) { args['city'] }, handler: ->(args, _) { "Cold in #{args['city']}" })
    calls = %w[Paris Oslo].map { |city| { id: city, name: 'weather', input: { 'city' => city } } }
    runner = build_runner(text: 'Compare the two forecasts', user: @user)
    runner.send(:append_parallel_reads, [], calls)
    verified = runner.instance_variable_get(:@read_dependencies).verify('read', 'compare', 'publish', { 'text' => 'Cold in Paris and Oslo' }) do |payload|
      sources = JSON.parse(payload).fetch('source_spans').to_h { |span| span.values_at('source', 'quote') }
      assert_equal ['Cold in Paris', 'Cold in Oslo'], sources.values
      JSON.generate(ready: true, citations: sources.map { |key, value| { source: key, quote: value } })
    end
    assert_equal 2, verified.size
  end

  def test_parallel_reads_use_openai_ids_and_isolate_one_failed_handler
    parent_thread = Thread.current
    ran = Queue.new
    Agent::ToolRegistry.register(name: 'weather', effect: :external_read, description: 'weather',
                                 parallel_key: ->(args) { args['city'] }, handler: ->(args, ctx) {
      raise 'worker received Telegram state' if ctx.key?(:api)
      ran << [args['city'], Thread.current != parent_thread, args.frozen? && args['city'].frozen?]
      raise IOError, 'weather unavailable' if args['city'] == 'West'
      'East: 2°C'
    })
    runner = build_runner(text: 'Compare East and West', user: @user)
    runner.instance_variable_set(:@api_type, 'openai')
    messages = []
    calls = %w[West East].map { |city| { id: city, name: 'weather', input: { 'city' => city } } }
    runner.send(:append_parallel_reads, messages, calls)
    assert_equal [%w[tool West], %w[tool East]], messages.map { |r| r.values_at(:role, :tool_call_id) }
    assert_equal 'error', JSON.parse(messages.first[:content])['status']
    assert_equal 'East: 2°C', messages.last[:content]
    refute runner.send(:live_answer_allowed?)
    partial = runner.send(:finalize_output, 'Invented', messages: [], system_prompt: '', tools: [], iteration: 2)
    assert_equal "Не удалось получить погоду для West.\nEast: 2°C", partial
    assert_equal [['East', true, true], ['West', true, true]], ran.size.times.map { ran.pop }.sort
  end

  def test_mixed_and_duplicate_batches_and_disabled_setting_use_serial_path
    Agent::ToolRegistry.register(name: 'weather', effect: :external_read, description: 'weather',
                                 parallel_key: ->(args) { args['city'] }, handler: ->(*) { 'ok' })
    runner = build_runner(text: 'Compare A and B', user: @user)
    reads = %w[A B].map { |city| { id: city, name: 'weather', input: { 'city' => city } } }
    assert runner.send(:parallel_read_batch?, reads)
    refute runner.send(:parallel_read_batch?, [reads.first, reads.first.merge(id: 'another')])
    refute runner.send(:parallel_read_batch?, [reads.first, reads.last.merge(name: 'compose_song')])
    Settings.chat_gpt['parallel_reads'] = false
    refute runner.send(:parallel_read_batch?, reads)
  end

  def test_parallel_reads_check_stop_while_handlers_are_still_running
    entered = Queue.new
    release = Queue.new
    finished = Queue.new
    progress = Object.new
    progress.define_singleton_method(:checkpoint!) { throw :stopped, :cancelled unless entered.empty? }
    jobs = %w[a b].map do |id|
      Agent::ParallelReads::Job.new(id, 'probe', {}.freeze, ->(*) {
        entered << id
        release.pop(timeout: 2)
        finished << id
        'late result'
      })
    end
    assert_equal :cancelled, catch(:stopped) { Agent::ParallelReads.run(jobs, progress: progress) }
    assert finished.empty?
  ensure
    2.times { release << true }
  end

  def test_failed_page_reads_cannot_support_a_comparison
    urls = %w[https://example.org/a https://example.org/b]
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'page', effect: :external_read,
                                 parallel_key: ->(args) { args.fetch('url') }, handler: ->(*) { WebSearch::PAGE_UNAVAILABLE })
    runner = build_runner(text: "Сравни #{urls.join(' и ')}", user: @user)
    calls = urls.map { |url| { id: url, name: 'fetch_page', input: { 'url' => url } } }
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_text('Invented comparison'))
    assert_equal urls.map { |url| "Не удалось прочитать #{url}." }.join("\n"), runner.run
    refute runner.send(:live_answer_allowed?)
  end

  def test_partial_parallel_page_results_keep_the_source_and_excerpt
    first, second = %w[https://example.org/a https://example.org/b]
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'page', effect: :external_read,
                                 parallel_key: ->(args) { args.fetch('url') }, handler: ->(args, ctx) {
      next WebSearch::PAGE_UNAVAILABLE if args['url'] == first
      ctx.fetch(:record_page).call(second, 'Capacity is 25 seats.')
      JSON.generate(page_text: 'Capacity is 25 seats.')
    })
    runner = build_runner(text: "Сравни #{first} и #{second}", user: @user)
    calls = [second, first].map { |url| { id: url, name: 'fetch_page', input: { 'url' => url } } }
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_text('Invented comparison'))
    assert_equal "#{second} — «Capacity is 25 seats.»\nНе удалось прочитать #{first}.", runner.run
  end

  def test_single_public_statistic_defers_a_duplicate_search_and_formats_the_answer
    url = 'https://stats.example.org/annual'
    queries = []
    authorized = []
    opened = []
    FakeGptMaster.tool_decision = ->(proposal) {
      authorized << proposal['name']
      { allow: true, source: nil, omit_flags: [], single_public_statistic: proposal['name'] == 'google_search' }
    }
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search',
      parallel_key: ->(args) { args.fetch('query') }, handler: ->(args, ctx) {
        queries << args.fetch('query')
        ctx.fetch(:record_text_search).call(args.fetch('query'), [{ title: 'Annual share', link: url }])
        "Annual share: #{url}"
      })
    Agent::ToolRegistry.register(name: 'fetch_page', effect: :external_read, description: 'page', handler: ->(args, ctx) {
      opened << args.fetch('url')
      page = "Intro. " * 800 + 'In 2025 the annual share was 7.4%. Speed: 74 км/ч. Census: 1,234 people.'
      ctx.fetch(:record_page).call(args.fetch('url'), page)
      page
    })
    calls = %w[annual-share alternate-search].map do |query|
      { id: query, name: 'google_search', input: { 'query' => query, 'media_type' => 'text' } }
    end
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_tool_call('fetch_page', { 'url' => url }),
                          anthropic_text(JSON.generate(value: '7.4%', source: url)))
    runner = build_runner(text: 'Какая доля возобновляемой энергии была в 2025 году?', user: @user)
    assert_equal "7.4% — [источник](#{url})", runner.run
    assert_equal ['annual-share'], queries
    assert_equal ['google_search'], authorized
    assert_equal [url], opened
    assert_includes FakeGptMaster.calls.last[:messages].inspect, 'In 2025 the annual share was 7.4%'
    assert_equal "74 км/ч — [источник](#{url})",
                 runner.send(:formatted_statistic, JSON.generate(value: '74 км/ч', source: url))
    refute runner.send(:formatted_statistic, JSON.generate(value: '9,2%', source: url))
    ['74%', '74 км', '$7.4 billion', '7.4–99%', '1.234 people'].each do |unsupported|
      refute runner.send(:formatted_statistic, JSON.generate(value: unsupported, source: url))
    end
    refute runner.send(:formatted_statistic, JSON.generate(value: '7.4%', source: 'https://example.net/unopened'))
  end

  def test_ordinary_search_in_same_batch_does_not_inherit_automatic_page_reads
    general = 'https://example.org/general'
    statistic = 'https://stats.example.org/census'
    FakeGptMaster.tool_decision = ->(proposal) {
      { allow: true, source: nil, omit_flags: [],
        single_public_statistic: proposal.dig('arguments', 'query') == 'census population' }
    }
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search',
      parallel_key: ->(args) { args.fetch('query') }, handler: ->(args, ctx) {
        query = args.fetch('query')
        url = query == 'census population' ? statistic : general
        ctx.fetch(:record_text_search).call(query, [{ title: 'Result', link: url }])
        "Result: #{url}"
      })
    opened = []
    Agent::ToolRegistry.register(name: 'fetch_page', effect: :external_read, description: 'page', handler: ->(args, ctx) {
      opened << args.fetch('url')
      ctx.fetch(:record_page).call(args.fetch('url'), 'Census population: 125000.')
      'Census population: 125000.'
    })
    calls = ['general overview', 'census population'].map do |query|
      { id: query, name: 'google_search', input: { 'query' => query, 'media_type' => 'text' } }
    end
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_text(JSON.generate(value: '125000', source: statistic)))
    runner = build_runner(text: 'Какая численность населения по переписи?', user: @user)
    assert_equal "125000 — [источник](#{statistic})", runner.run
    assert_equal [statistic], opened
  end

  def test_statistic_no_tool_finalizer_keeps_the_figure_contract
    url = 'https://stats.example.org/annual'
    runner = build_runner(text: 'Какая доля возобновляемой энергии была в 2025 году?', user: @user)
    runner.instance_variable_set(:@single_public_statistic, true)
    runner.send(:record_search_discovery, 'annual energy share', [{ link: url }])
    runner.send(:record_page, url, 'In 2025 the annual share was 7.4%.')
    Agent::ToolRegistry.register(name: 'calculate', effect: :read, description: 'calculate', handler: ->(*) { '7.4' })
    calls = Array.new(Agent::Runner::MAX_ITERATIONS) { anthropic_tool_call('calculate', {}) }
    FakeGptMaster.enqueue(*calls, JSON.generate(value: '7.4%', source: url))
    assert_equal "7.4% — [источник](#{url})", runner.run
    assert_includes FakeGptMaster.calls.last[:messages].inspect, 'Дай один показатель'
  end

  def test_partial_web_research_preserves_the_answer_from_an_opened_source
    primary, secondary = %w[https://stats.example.org/annual https://news.example.org/article]
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search',
      parallel_key: ->(args) { args.fetch('query') }, handler: ->(*_args) { 'Directory of search results' })
    Agent::ToolRegistry.register(name: 'fetch_page', effect: :external_read, description: 'page',
      parallel_key: ->(args) { args.fetch('url') }, handler: ->(args, ctx) {
        next WebSearch::PAGE_UNAVAILABLE if args['url'] == secondary

        ctx.fetch(:record_page).call(primary, 'In 2025 the share was 7.4%.')
        JSON.generate(page_text: 'In 2025 the share was 7.4%.')
      })
    runner = build_runner(text: 'Какая доля возобновляемой энергии была в 2025 году?', user: @user)
    runner.send(:record_search_discovery, 'annual energy share', [primary, secondary].map { |link| { link: link } })
    calls = [{ id: 'a', name: 'google_search', input: { 'query' => 'annual energy share', 'media_type' => 'text' } },
             { id: 'b', name: 'fetch_page', input: { 'url' => secondary } },
             { id: 'c', name: 'fetch_page', input: { 'url' => primary } }]
    answer = "7,4% в 2025 году. [Статистика](#{primary})"
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_text(answer))
    assert_equal answer, runner.run
  end

  def test_partial_web_synthesis_requires_all_cited_sources_to_be_opened
    primary, secondary = %w[https://stats.example.org/annual https://news.example.org/article]
    runner = build_runner(text: 'Какая доля возобновляемой энергии была в 2025 году?', user: @user)
    runner.send(:record_search_discovery, 'annual energy share', [primary, secondary].map { |link| { link: link } })
    runner.send(:record_page, primary, 'In 2025 the share was 7.4%.')
    refute runner.send(:use_search_synthesis?, "7,4% в 2025 году. [Статистика](#{primary}), [Обзор](#{secondary})")
  end

  def test_search_draft_cannot_replace_the_outcome_of_an_independent_read
    url = 'https://stats.example.org/annual'
    runner = build_runner(text: 'Какая доля возобновляемой энергии была в 2025 году и какая погода в Париже?', user: @user)
    runner.send(:record_search_discovery, 'annual energy share', [{ link: url }])
    runner.send(:record_page, url, 'In 2025 the share was 7.4%.')
    evidence = runner.instance_variable_get(:@parallel_evidence)
    evidence[['weather', { 'city' => 'Париж' }]] = Agent::ParallelReads::Outcome.new('offline', nil, true)
    refute runner.send(:use_search_synthesis?, "7,4% в 2025 году. [Статистика](#{url})")
    assert_equal 'Не удалось получить погоду для Париж.', runner.send(:partial_parallel_reply)
  end

  def test_partial_web_research_does_not_dump_discovery_results_without_a_readable_source
    url = 'https://stats.example.org/annual'
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search',
      parallel_key: ->(args) { args.fetch('query') }, handler: ->(*_args) { '1. Stale result from 2024' })
    Agent::ToolRegistry.register(name: 'fetch_page', effect: :external_read, description: 'page',
      parallel_key: ->(args) { args.fetch('url') }, handler: ->(*_args) { WebSearch::PAGE_UNAVAILABLE })
    runner = build_runner(text: 'Какая доля возобновляемой энергии была в 2025 году?', user: @user)
    runner.send(:record_search_discovery, 'annual energy share', [{ link: url }])
    calls = [{ id: 'a', name: 'google_search', input: { 'query' => 'annual energy share', 'media_type' => 'text' } },
             { id: 'b', name: 'fetch_page', input: { 'url' => url } }]
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), anthropic_text("9,2%. #{url}"))
    assert_equal 'Пока не знаю ответа.', runner.run
  end

  def test_parallel_read_deadline_releases_the_worker
    pool = Concurrent::ThreadPoolExecutor.new(max_threads: 1, max_queue: 0, synchronous: true)
    exited = Queue.new
    blocked = Queue.new
    job = Agent::ParallelReads::Job.new('a', 'probe', {}, ->(*) {
      begin
        blocked.pop
      ensure
        exited << true
      end
    })
    assert Agent::ParallelReads.run([job], pool: pool, progress: nil, seconds: 0.1).fetch('a').failed
    assert exited.pop(timeout: 1)
    probe = Agent::ParallelReads::Job.new('b', 'probe', {}, ->(*) { 'ready' })
    assert_equal 'ready', Agent::ParallelReads.run([probe], pool: pool, progress: nil, seconds: 1).fetch('b').text
  ensure
    blocked << true
    pool.shutdown
  end

  def test_parallel_read_timeout_on_saturated_pool_never_invokes_handler
    rejected = Object.new
    rejected.define_singleton_method(:post) { |*| raise Concurrent::RejectedExecutionError }
    job = Agent::ParallelReads::Job.new('a', 'probe', {}.freeze, ->(*) { flunk 'over capacity' })
    result = Agent::ParallelReads.run([job], pool: rejected, progress: nil, seconds: 0.02).fetch('a')
    assert result.failed
    assert_equal 'Timeout::Error', JSON.parse(result.text)['error_class']
  end

  def test_generic_reply_to_a_link_redirects_a_search_proposal_to_the_link
    url = 'https://example.org/program?day=2'
    parent = { 'id' => 80, 'thread' => 9, 'msg' => url }
    queries = record_inline_search_queries
    opened = []
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'read a page', effect: :external_read,
                                 handler: ->(args, _) { opened << args['url']; 'Встреча начинается в 18:30.' })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'программа встреч', 'media_type' => 'text' }),
                          anthropic_tool_call('fetch_page', { 'url' => url }),
                          anthropic_text('Встреча начинается в 18:30.'))
    reply = build_runner(text: 'Бот, что там?', user: @user, context: [parent].to_json,
                         forum_thread_id: 9, reply_to_message_id: 80).run
    assert_empty queries
    assert_equal [url], opened
    assert_equal 'Встреча начинается в 18:30.', reply
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_summarize_a_supplied_url_allows_reading_the_source
    url = 'https://example.org/faq'
    opened = []
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'read a page', effect: :external_read,
                                 handler: ->(args, _) { opened << args['url']; 'Page contents' })
    runner = build_runner(text: "Summarize: #{url}", user: @user)
    assert_equal 'Page contents', runner.send(:execute_tool, 'fetch_page', { 'url' => url })
    assert_equal [url], opened
  end

  def test_reply_link_page_text_returns_to_the_agent_in_the_original_turn
    url = 'https://example.org/rates'
    parent = { 'id' => 80, 'thread' => 9, 'msg' => url }
    page = Object.new
    fetched = []
    page.define_singleton_method(:page) { |target, deadline:| fetched << target; 'Morning pass costs 12 credits.' }
    load File.expand_path('../lib/agent/tools/fetch_page.rb', __dir__)
    FakeGptMaster.enqueue(anthropic_tool_call('fetch_page', { 'url' => url }), anthropic_text('Утренний билет стоит 12 кредитов.'))
    runner = build_runner(text: 'Что там?', user: @user, context: [parent].to_json,
                          forum_thread_id: 9, reply_to_message_id: 80)
    WebSearch::PublicFetch.stub(:new, page) { assert_equal 'Утренний билет стоит 12 кредитов.', runner.run }
    assert_equal [url], fetched
    assert_includes FakeGptMaster.calls.last[:messages].inspect, '12 credits'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_web_search_results_can_be_opened_in_the_next_tool_iteration
    url = 'https://example.org/schedule'
    load File.expand_path('../lib/agent/tools/google_search.rb', __dir__)
    load File.expand_path('../lib/agent/tools/fetch_page.rb', __dir__)
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    provider = Object.new
    provider.define_singleton_method(:search) { |query, kind:, deadline:|
      OpenStruct.new(status: :ok, sources: [{ url: url, title: 'Schedules', excerpt: 'Festival timetable' }])
    }
    page = Object.new
    page.define_singleton_method(:page) { |target, deadline:| 'Doors open at 18:15' if target == url }
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'festival schedule', 'media_type' => 'text' }),
                          anthropic_tool_call('fetch_page', { 'url' => url }), anthropic_text('Начало в 18:15.'))
    WebSearch::Provider.stub(:new, provider) do
      WebSearch::PublicFetch.stub(:new, page) do
        assert_equal 'Начало в 18:15.', build_runner(text: 'Расписание фестиваля', user: @user).run
      end
    end
    assert_includes FakeGptMaster.calls.last[:messages].inspect, 'Doors open at 18:15'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_page_reader_ignores_links_from_other_topics_and_unrelated_history
    allowed = 'https://example.org/program'
    foreign = 'https://example.org/another-topic'
    ambient = 'https://example.org/earlier-message'
    rows = [{ 'id' => 80, 'thread' => 4, 'msg' => foreign },
            { 'id' => 79, 'thread' => 9, 'msg' => ambient },
            { 'id' => 80, 'thread' => 9, 'msg' => allowed }]
    fetched = []
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'read a page', effect: :external_read,
                                 handler: ->(args, _) { fetched << args.fetch('url'); 'Programme' })
    runner = build_runner(text: 'Что там?', user: @user, context: rows.to_json, forum_thread_id: 9, reply_to_message_id: 80)
    [foreign, ambient, allowed].each { |url| runner.send(:execute_tool, 'fetch_page', { 'url' => url }) }
    assert_equal [allowed], fetched
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_brave_hides_and_blocks_arbitrary_page_reads
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'fetch', handler: ->(*_args) { flunk 'ran arbitrary fetch' })
    FakeGptMaster.enqueue(anthropic_tool_call('fetch_page', { 'url' => 'https://example.org' }), anthropic_text('Не удалось открыть.'))
    runner = build_runner(text: 'Открой страницу', user: @user, message_id: 73)
    assert_equal 'Не удалось открыть.', runner.run
    assert_includes FakeGptMaster.calls.last[:messages].inspect, 'Укажи ссылку из запроса'
    assert_empty BackgroundTask.where(chat_id: 100, task_type: WebSearch::TASK_TYPE)
  end

  def test_explicit_research_gets_one_tool_reminder_when_the_agent_skips_it
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    queries = []
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search', handler: ->(args, _) {
      queries << args['query']
      'Билеты доступны с понедельника.'
    })
    FakeGptMaster.enqueue(anthropic_text('Я не могу поискать.'),
                          anthropic_tool_call('google_search', { 'query' => 'билеты в Казань', 'media_type' => 'text' }),
                          anthropic_text('Билеты доступны с понедельника.'))
    reply = build_runner(text: 'Погугли железнодорожные билеты в Казань', user: @user, message_id: 74).run
    assert_equal ['билеты в Казань'], queries
    assert_includes FakeGptMaster.calls.last[:messages].inspect, 'Билеты доступны с понедельника.'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_compact_photo_request_runs_in_the_agent_turn
    queries = record_inline_search_queries
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'скот за рулём', 'media_type' => 'photo' }),
                          anthropic_text('Готово.'))
    build_runner(text: 'фото скот за рулём', user: @user).run
    assert_equal ['скот за рулём'], queries
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_brave_photo_subject_excludes_an_independent_radio_order
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    searches = record_inline_search_queries
    Agent::ToolRegistry.register(name: 'radio_request', description: 'queue', handler: ->(*_args) { 'Кино — Группа крови' })
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'photo', name: 'google_search', input: { 'query' => 'котика', 'media_type' => 'photo' } },
      { id: 'order', name: 'radio_request', input: { 'query' => 'Кино' } }
    ]))

    reply = build_runner(text: 'фото котика и поставь Кино', user: @user, message_id: 89).run

    assert_equal ['котика'], searches
    assert_includes FakeGptMaster.calls.last[:messages].inspect, 'Кино — Группа крови'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_agent_rechecks_an_unsourced_current_price_when_time_word_precedes_the_subject
    queries = record_inline_search_queries
    FakeGptMaster.enqueue(anthropic_text('Себестоимость около 87 тысяч долларов.'),
                          anthropic_tool_call('google_search', { 'query' => 'актуальная себестоимость биткоина', 'media_type' => 'text' }),
                          anthropic_text('Не удалось установить актуальную цену.'))
    reply = build_runner(text: 'какая сейчас брек евен цена биткоина для майнеров', user: @user).run
    assert_equal ['актуальная себестоимость биткоина'], queries
    refute_includes reply, '87 тысяч'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_sqlite_search_remains_available_during_hindsight_billing_outage
    %w[hindsight_recall hindsight_reflect knowledge_search].each do |name|
      Agent::ToolRegistry.register(name: name, description: name, handler: ->(*) { 'ok' })
    end
    FakeGptMaster.enqueue(anthropic_text('Привет.'))
    HindsightMemory.stub(:available_for_lookup?, false) do
      build_runner(text: 'Привет', user: @user).run
    end
    tools = FakeGptMaster.calls.first[:tools].map { |t| t[:name] }
    assert_includes tools, 'knowledge_search'
    refute_includes tools, 'hindsight_recall'
    refute_includes tools, 'hindsight_reflect'
    assert_empty BackgroundTask.where(task_type: 'hindsight_memory')
  end

  def test_short_refinement_passes_historical_cutoff_to_the_agent
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    searches = []
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, _) { searches << args['query']; 'Источник не найден.' })
    params = { kind: 'web', query: 'городской фестиваль 1985', question: 'Найди публикацию о фестивале до 1985 года',
               forum_thread_id: nil, reply_receipt: { message_id: 501 } }
    BackgroundTask.create!(chat_id: 100, task_type: WebSearch::TASK_TYPE, status: 'done', delivery_status: 'delivered',
      external_id: 'web_search:100:499', params: params.to_json)
    Message.create!(chat_id: 100, message_id: 501, role: 'bot', body: '[Ответ веб-поиска]',
                    reply_to_message_id: 499, message_thread_id: 499)
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'городской фестиваль до 1985 года', 'media_type' => 'text' }),
                          anthropic_text('Источник не найден.'))
    build_runner(text: 'Ну так проверь', user: @user, message_id: 503, reply_to_message_id: 501).run
    initial = FakeGptMaster.calls.first[:messages].to_json
    assert_includes initial, params[:question]
    assert_includes initial, params[:query]
    assert_includes initial, 'Ну так проверь'
    assert_equal ['городской фестиваль до 1985 года'], searches
    refute BackgroundTask.exists?(external_id: 'web_search:100:503')
  end

  def test_brave_proof_followup_searches_the_replied_to_claim_when_the_model_skips_search
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    searches = record_inline_search_queries
    FakeGptMaster.enqueue(anthropic_text('Источник не нужен.'),
                          anthropic_tool_call('google_search', { 'query' => 'пруф', 'media_type' => 'text' }),
                          anthropic_text('Не удалось проверить.'))
    context = JSON.generate([{
      id: 502, role: 'bot', thread: 40, msg: 'По данным NASA: на Марсе самые большие пылевые бури.'
    }])

    reply = build_runner(text: 'пруфани', user: @user, message_id: 503,
                         context: context, reply_to_message_id: 502, forum_thread_id: 40).run

    assert_equal ['По данным NASA: на Марсе самые большие пылевые бури.'], searches
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)

  end

  def test_brave_proof_followup_replaces_a_subjectless_tool_query
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    searches = record_inline_search_queries
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'пруфани', 'media_type' => 'text' }))
    context = JSON.generate([{ id: 502, role: 'bot', msg: 'Марс покрыт пылью (https://science.nasa.gov/mars/).' }])

    build_runner(text: 'пруфани', user: @user, message_id: 503,
                 context: context, reply_to_message_id: 502).run

    assert_equal ['Марс покрыт пылью.'], searches
  end

  def test_brave_proof_prefers_selected_quote_and_keeps_private_attribution_in_chat
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    searches = record_inline_search_queries
    call = anthropic_tool_call('google_search', { 'query' => 'пруфани', 'media_type' => 'text' })
    FakeGptMaster.enqueue(call, anthropic_text('Найден публичный источник.'))
    public_context = JSON.generate([{
      id: 502, role: 'bot', msg: 'Луна заметна ночью. NASA сообщает: Марс покрыт пылью.', quote: 'Марс покрыт пылью.'
    }])
    private_context = JSON.generate([{ id: 504, role: 'bot', msg: 'Это сказал Иван в нашем чате.' }])

    build_runner(text: 'пруфани', user: @user, message_id: 503,
                 context: public_context, reply_to_message_id: 502).run
    FakeGptMaster.enqueue(call, anthropic_text('Нужно найти точное сообщение в чате.'))
    reply = build_runner(text: 'пруфани', user: @user, message_id: 505,
                         context: private_context, reply_to_message_id: 504).run

    assert_equal ['Марс покрыт пылью.'], searches
    assert_includes reply, 'в чате'
  end

  def test_private_proof_acknowledges_the_selected_quote_when_the_model_denies_receiving_it
    FakeGptMaster.enqueue(anthropic_text('В этой ветке я не нахожу ни сообщения, на которое ты ответил, ни цитаты.'))
    context = JSON.generate([{
      id: 501, role: 'bot', msg: 'Лена написала в нашем чате: «Я завтра иду к врачу».',
      quote: 'Я завтра иду к врачу'
    }])

    answer = build_runner(text: 'пруфани', user: @user, message_id: 502,
                          reply_to_message_id: 501, context: context).run

    assert_match(/Вижу выделенную цитату/, answer)
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_proof_keeps_a_private_reply_local_when_the_selected_quote_hides_its_context
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    selection = 'Завтра я уезжаю на дачу.'
    context = JSON.generate([{
      id: 501, role: 'user', thread: 40,
      msg: "В нашем чате Алексей написал: #{selection}", quote: selection
    }])
    %w[google_search fetch_page knowledge_search].each do |name|
      Agent::ToolRegistry.register(name: name, description: 'external', handler: ->(*_args) { flunk "ran #{name}" })
    end
    history_topics = []
    Agent::ToolRegistry.register(name: 'load_messages', description: 'history', handler: ->(_input, ctx) {
      history_topics << ctx.fetch(:forum_thread_id)
      'В этой теме нужно проверить исходную реплику.'
    })
    FakeGptMaster.enqueue(
      anthropic_multi_tool([
        { id: 'a', name: 'google_search', input: { 'query' => selection, 'media_type' => 'text' } },
        { id: 'b', name: 'fetch_page', input: { 'url' => 'https://example.com' } },
        { id: 'c', name: 'knowledge_search', input: { 'query' => selection } },
        { id: 'd', name: 'load_messages', input: { 'anchor_id' => 501 } }
      ]),
      anthropic_text('Нужна исходная реплика в этой теме.')
    )

    reply = build_runner(text: 'пруфани', user: @user, message_id: 502,
                         context: context, reply_to_message_id: 501, forum_thread_id: 40).run

    assert_includes reply, 'Вижу выделенную цитату'
    assert_equal ['load_messages'], FakeGptMaster.calls.first[:tools].map { |tool| tool[:name] }
    assert_equal [40], history_topics
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_proof_clarifies_without_a_full_same_topic_referent
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*_args) { flunk 'ran synchronous search' })
    cases = [
      [nil, []],
      [501, [{ id: 501, thread: 41, msg: 'Утверждение из соседней темы.' }]],
      [501, [{ id: 501, thread: 40, quote: 'Выделенный фрагмент без исходного текста.' }]]
    ]

    cases.each do |reply_to, rows|
      reply = build_runner(text: 'пруфани', user: @user, message_id: 502,
                           context: JSON.generate(rows), reply_to_message_id: reply_to, forum_thread_id: 40).run
      assert_equal 'Уточни, какое утверждение или тему проверить.', reply
    end
    assert_empty FakeGptMaster.calls
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_proof_clarifies_unattributed_claims_and_ignores_a_public_link_in_another_sentence
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*_args) { flunk 'ran synchronous search' })
    quote = 'Завтра Маша уезжает в Каширу.'
    cases = [
      { id: 501, thread: 40, msg: "Алексей переслал это: #{quote}", quote: quote },
      { id: 501, thread: 40, msg: "Материалы о Марсе (https://science.nasa.gov/mars/). #{quote}", quote: quote },
      { id: 501, thread: 40, msg: 'Марс покрыт пылью.' },
      { id: 501, thread: 40, msg: 'NASA сообщает: Марс покрыт пылью.', quote: quote },
      { id: 501, thread: 40, msg: 'NASA сообщает: Марс покрыт пылью и посылку забрала Маша.', quote: 'посылку забрала Маша.' }
    ]

    cases.each do |row|
      reply = build_runner(text: 'пруфани', user: @user, message_id: 502,
                           context: JSON.generate([row]), reply_to_message_id: 501, forum_thread_id: 40).run
      assert_equal 'Уточни, какое утверждение или тему проверить.', reply
    end
    assert_empty FakeGptMaster.calls
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_explicit_proof_uses_current_request_instead_of_an_unattributed_reply
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    searches = record_inline_search_queries
    question = 'Пруфани, что Марс покрыт пылью.'
    FakeGptMaster.enqueue(anthropic_text('Источник не нужен.'), anthropic_tool_call('google_search', { 'query' => question, 'media_type' => 'text' }))
    context = JSON.generate([{ id: 501, thread: 40, msg: 'Завтра Маша уезжает в Каширу.' }])

    build_runner(text: question, user: @user, message_id: 502,
                 context: context, reply_to_message_id: 501, forum_thread_id: 40).run

    assert_equal [question], searches
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_explicit_proof_about_a_local_conversation_cannot_send_the_user_request_to_search
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'external', handler: ->(*_args) { flunk 'ran synchronous search' })
    Agent::ToolRegistry.register(name: 'load_messages', description: 'history', handler: ->(*_args) { 'Локальная история.' })
    question = 'Пруфани, что Оля написала в нашем чате «я иду к врачу».'
    FakeGptMaster.enqueue(
      anthropic_tool_call('google_search', { 'query' => question, 'media_type' => 'text' }),
      anthropic_text('Нужно проверить это по истории темы.')
    )

    reply = build_runner(text: question, user: @user, message_id: 502, forum_thread_id: 40).run

    assert_equal 'Нужно проверить это по истории темы.', reply
    assert_equal ['load_messages'], FakeGptMaster.calls.first[:tools].map { |tool| tool[:name] }
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_selected_entry_code_cannot_borrow_nasa_attribution
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'external', handler: ->(*_args) { flunk 'ran synchronous search' })
    quote = 'мой домофон 0000'
    context = JSON.generate([{
      id: 501, thread: 40, msg: "NASA сообщает: Марс покрыт пылью, а #{quote}.", quote: quote
    }])
    FakeGptMaster.enqueue(
      anthropic_tool_call('google_search', { 'query' => quote, 'media_type' => 'text' }),
      anthropic_text('Проверь исходную реплику в чате.')
    )

    reply = build_runner(text: 'пруфани', user: @user, message_id: 502,
                         context: context, reply_to_message_id: 501, forum_thread_id: 40).run

    assert_includes reply, 'Вижу выделенную цитату'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_translation_and_fictional_quotes_do_not_require_external_sources
    [
      ['Переведи дословно «The sky is blue».', 'Небо голубое.'],
      ['Придумай смешную цитату про чайник.', '«У чайника тоже бывает точка кипения».']
    ].each do |request, response|
      FakeGptMaster.enqueue(anthropic_text(response))
      assert_equal response, build_runner(text: request, user: @user).run
    end
  end

  def test_user_supplied_lyrics_do_not_trigger_factual_quotation_search
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search',
                                 handler: ->(*) { flunk 'lyrics do not need external sources' })
    Agent::ToolRegistry.register(name: 'compose_song', description: 'compose', handler: ->(*) {
      Agent::ToolResult.action(status: :queued, action: 'compose_song', task_id: 7,
                               task_type: 'suno_generate', phase: :queued, user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(
      anthropic_tool_call('compose_song', { 'lyrics' => 'Glass harbor calls us home.' }),
      anthropic_text('Задача #7 поставлена в очередь.')
    )

    text = "Сочини новую песню. Спой дословно эти слова:\nGlass harbor calls us home."
    assert_equal 'Задача #7 поставлена в очередь.', build_runner(text: text, user: @user).run
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_song_receipt_finishes_a_standalone_brief_before_status_or_extra_model_turns
    FakeGptMaster.tool_decision = { allow: true, source: nil, single_result: true, omit_flags: [] }
    Agent::ToolRegistry.register(name: 'compose_song', description: 'compose', handler: ->(*) {
      Agent::ToolResult.action(status: :queued, action: 'compose_song', task_id: 43, task_type: 'suno_generate',
                               phase: :queued, user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('compose_song', { 'theme' => 'лето' }))
    text = "Сделай трек\nStyle: synth-pop, 130 bpm\n—\n[Verse 1]\nЧто там с задачей, ветер скажи?"
    assert_equal 'Задача #43 поставлена в очередь.', build_runner(text: text, user: @user).run
    assert_equal 1, FakeGptMaster.calls.count { |call| call[:method] == :call_raw }

  end

  def test_song_quota_failure_survives_search_terms_inside_the_lyrics
    FakeGptMaster.tool_decision = { allow: true, source: nil, single_result: true, omit_flags: [] }
    message = 'Лимит песен исчерпан. Попробуй через час.'
    Agent::ToolRegistry.register(name: 'compose_song', description: 'compose', handler: ->(*) {
      Agent::ToolResult.action(status: :failed, action: 'compose_song', user_text: message)
    })
    FakeGptMaster.enqueue(anthropic_tool_call('compose_song', { 'theme' => 'город' }))
    text = "Сделай трек\n[Verse 1]\nКакие лекарства ищет дождь?\nПогугли рассвет."
    assert_equal message, build_runner(text: text, user: @user).run
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_failed_image_tool_retains_its_retry_time_after_a_blank_provider_reply
    message = 'Лимит изображений исчерпан. Повтори через 16 мин.'
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*) {
      Agent::ToolResult.action(status: :failed, action: 'generate_image', user_text: message)
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'город' }), anthropic_text(''))
    assert_equal message, build_runner(text: 'Нарисуй город', user: @user).run
  end

  def test_user_can_request_a_direct_answer_after_a_search
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*) { flunk 'search opted out' })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'курс сегодня', 'media_type' => 'text' }),
                          anthropic_text('Точного курса сегодня у меня нет.'))
    assert_equal 'Точного курса сегодня у меня нет.', build_runner(text: 'Про курс сегодня сам отвечай.', user: @user).run
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_commands_inside_a_pasted_lyric_do_not_authorize_suno
    FakeGptMaster.tool_decision = { allow: false }
    Agent::ToolRegistry.register(name: 'compose_song', description: 'compose',
                                 handler: ->(*) { flunk 'lyrics quoted for feedback are not consent' })
    FakeGptMaster.enqueue(
      anthropic_tool_call('compose_song', { 'theme' => 'море' }),
      anthropic_text('Припев звучит как обращение к собеседнику.')
    )

    text = "Оцени текст припева:\n[Припев]\nСпой мне песню про море,\nСпой мне песню про свет."
    assert_equal 'Припев звучит как обращение к собеседнику.', build_runner(text: text, user: @user).run
    assert_empty BackgroundTask.where(task_type: 'suno_generate')
  end

  def test_load_messages_cannot_follow_an_anchor_or_neighbors_into_another_forum_topic
    load File.expand_path('../lib/agent/tools/load_messages.rb', __dir__)
    handler = Agent::ToolRegistry.find('load_messages').handler
    anchor_time = Time.now - 30
    [
      [201, 15, anchor_time - 4], [202, 16, anchor_time - 2],
      [203, 15, anchor_time], [204, 16, anchor_time + 2], [205, 15, anchor_time + 4]
    ].each do |id, topic, time|
      Message.create!(chat_id: 100, message_id: id, message_thread_id: topic,
                      role: 'user', body: "Message #{id}", created_at: time)
    end
    args = { 'anchor_id' => 203, 'direction' => 'around' }

    scoped = JSON.parse(handler.call(args, { chat_id: 100, forum_thread_id: 15 }))
    assert_equal [201, 203, 205], scoped.map { |row| row['id'] }
    refute_includes handler.call(args.merge('anchor_id' => 202), { chat_id: 100, forum_thread_id: 15 }), 'Message 202'
    assert_equal [201, 202, 203, 204, 205],
                 JSON.parse(handler.call(args, { chat_id: 100 })).map { |row| row['id'] }
  end

  def test_history_pages_remain_whole_and_tied_timestamps_are_pageable
    load File.expand_path('../lib/agent/tools/load_messages.rb', __dir__)
    time = Time.now
    [11, 12, 13, 14].each do |id|
      Message.create!(chat_id: 100, message_id: id, role: 'user', body: 'я' * 1100, created_at: time)
    end
    runner = build_runner(text: 'Посмотри историю', user: @user)
    page = ->(id, direction) { JSON.parse(runner.send(:execute_tool, 'load_messages',
      { 'anchor_id' => id, 'direction' => direction, 'count' => 3 })) }
    assert_equal [11, 12, 13], page.call(14, 'before').map { |r| r['id'] }
    assert_equal [12, 13, 14], page.call(11, 'after').map { |r| r['id'] }
    assert_equal [11, 12, 13], page.call(12, 'around').map { |r| r['id'] }
    Message.where(chat_id: 100, message_id: 13).update_all(body: 'я' * 16_001)
    assert_includes runner.send(:execute_tool, 'load_messages', { 'anchor_id' => 14, 'count' => 3 }), 'меньшим count'
    assert_includes runner.send(:execute_tool, 'load_messages', { 'anchor_id' => 14, 'count' => 1 }), 'Текст не прочитан'
  end

  def test_brave_does_not_search_for_a_pasted_source_text_after_an_explanation_request
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search',
                                 handler: ->(*_args) { flunk 'ran synchronous search' })
    FakeGptMaster.enqueue(
      anthropic_tool_call('google_search', { 'query' => 'актуальные правила', 'media_type' => 'text' }),
      anthropic_text('В присланном тексте сказано, что комиссия изменила правила.')
    )
    context = JSON.generate([
      { id: 502, role: 'user', who: { uid: @user.uid }, msg: 'обьясни че там написано' },
      { id: 503, role: 'bot', reply_to: 502, msg: 'Страницу не удалось открыть.' }
    ])
    pasted = 'Сегодня комиссия объявила об изменении правил для участников. ' * 6

    reply = build_runner(text: pasted, user: @user, context: context,
                         reply_to_message_id: 503, message_id: 504).run

    assert_includes reply, 'В присланном тексте'
    assert_empty BackgroundTask.where(chat_id: 100, task_type: WebSearch::TASK_TYPE)
  end

  def test_tool_wide_denial_skips_rephrased_calls_for_this_turn_only
    checks = []
    FakeGptMaster.tool_decision = ->(proposal) { checks << proposal; { allow: false, denial_scope: 'tool' } }
    Agent::ToolRegistry.register(name: 'publish_card', description: 'publish', handler: ->(*) { flunk 'posted' })
    FakeGptMaster.enqueue(anthropic_tool_call('publish_card', {'title'=>'A'}),
                          anthropic_tool_call('publish_card', {'title'=>'B'}), anthropic_text('Обсудим идеи.'))
    assert_equal 'Обсудим идеи.', build_runner(text: 'Какие есть варианты?', user: @user).run
    assert_equal 1, checks.size
    refute_includes FakeGptMaster.calls.last[:tools].to_s, 'publish_card'
    build_runner(text: 'Теперь опубликуй.', user: @user).send(:execute_tool,'publish_card',{'title'=>'A'})
    assert_equal 2, checks.size
  end

  def test_authorization_timeout_reports_that_the_tool_never_started
    FakeGptMaster.tool_decision = ->(_) { raise Timeout::Error }
    Agent::ToolRegistry.register(name: 'publish_card', description: 'publish', handler: ->(*) { flunk 'posted' })
    runner = build_runner(text: 'Опубликуй карточку.', user: @user)
    FakeGptMaster.enqueue(anthropic_tool_call('publish_card', {}), nil)
    warnings = []
    LOGGER.stub(:warn, ->(msg) { warnings << msg }) do
      assert_equal Agent::ToolAuthorization::TIMEOUT_REPLY, runner.run
    end
    assert warnings.any? { |msg| msg.include?('Tool authorization timed out: publish_card') }
  end

  def test_read_authorization_timeout_does_not_repeat_for_a_rephrased_target
    checks = []
    FakeGptMaster.tool_decision = ->(proposal) { checks << proposal; raise Timeout::Error }
    Agent::ToolRegistry.register(name: 'view_image', description: 'view', effect: :external_read,
                                 handler: ->(*) { flunk 'unauthorized download' })
    FakeGptMaster.enqueue(anthropic_tool_call('view_image', {'message_id' => 51}),
                          anthropic_tool_call('view_image', {'message_id' => 52}))
    runner = build_runner(text: 'Посмотри изображение.', user: @user)
    assert_equal Agent::ToolAuthorization::TIMEOUT_REPLY, runner.run
    assert_equal 1, checks.size
    assert_equal 2, runner.last_turn_metrics[:iterations]
    assert_equal 'authorization_timeout', runner.last_turn_metrics[:status]
  end

  def test_photo_in_reply_chain_is_a_scoped_read
    seen = []
    FakeGptMaster.tool_decision = ->(_) { flunk 'supplied photo needs no model authorization' }
    Agent::ToolRegistry.register(name: 'view_image', description: 'view', effect: :external_read,
                                 handler: ->(args, _) { seen << args['message_id']; 'read' })
    Message.create!(chat_id: 100, message_id: 40, message_thread_id: 7, role: 'bot',
                    attachment_photo_file_id: 'photo')
    runner = build_runner(text: 'Посмотри изображение.', user: @user, reply_to_message_id: 40,
                          forum_chat: true, forum_thread_id: 7)
    assert_equal 'read', runner.send(:execute_tool, 'view_image', {'message_id' => 40})
    assert_equal [40], seen
  end

  def test_two_image_denials_stop_the_remaining_calls_in_the_same_batch
    checks = []
    FakeGptMaster.tool_decision = ->(proposal) { checks << proposal; { allow: false, denial_scope: 'proposal' } }
    Agent::ToolRegistry.register(name: 'generate_image', description: 'edit', effect: :paid,
                                 handler: ->(*) { flunk 'unauthorized edit' })
    calls = (1..3).map { |id| { id: "image_#{id}", name: 'generate_image', input: { 'prompt' => "edit #{id}" } } }
    FakeGptMaster.enqueue(anthropic_multi_tool(calls))
    runner = build_runner(text: 'Исправь фото.', user: @user)
    assert_equal Agent::Runner::IMAGE_AUTHORIZATION_DENIED, runner.run
    assert_equal 2, checks.size
    assert_equal 'authorization_denied', runner.last_turn_metrics[:status]
  end

  def test_echoed_dependency_keeps_the_web_prerequisite_before_an_illustration
    started = []
    FakeGptMaster.tool_decision = {
      allow: true, source: nil, omit_flags: [], check_dependency: 'web',
      image_mode: 'create', image_text_deliverable: true
    }
    # Exercise a provider response that omits the canonical output field.
    judge = Agent::ToolAuthorization.method(:decide)
    parse = ->(ctx, text, proposal, &_model) do
      judge.call(ctx, text, proposal) { FakeGptMaster.tool_decision.to_json }
    end
    Agent::ToolRegistry.register(name: 'generate_image', description: 'image', effect: :paid, evidence_arguments: %w[prompt],
                                 handler: ->(*args) { started << args; 'queued' })
    runner = build_runner(text: 'Проанализируй доклад и нарисуй иллюстрацию.', user: @user)
    url = 'https://museum-example.org/report'
    fact = 'По данным museum-example.org, выставка открылась в пятницу.'
    Agent::ToolAuthorization.stub(:decide, parse) do
      assert_includes runner.send(:execute_tool, 'generate_image', { 'prompt' => fact }), Agent::ReadDependencies::RETRY
      assert_empty started
      runner.send(:record_page, url, 'Выставка открылась в пятницу.')
      citations = [{ 'source' => url, 'quote' => 'Выставка открылась в пятницу.' }]
      FakeGptMaster.enqueue(JSON.generate(ready: true, citations: citations))
      assert_equal 'queued', runner.send(:execute_tool, 'generate_image', { 'prompt' => fact })
      assert_equal citations, started.first.last.fetch(:verified_sources)
    end
    assert_equal 1, started.size
  end

  def test_illustration_with_echoed_dependency_queues_a_new_image_and_keeps_analysis
    stub_settings!(auth: { 'rate_limits' => {} })
    image_tool = @saved_tools.find { |tool| tool.name == 'generate_image' }
    Agent::ToolRegistry.register(name: image_tool.name, effect: image_tool.effect, evidence_arguments: image_tool.evidence_arguments,
                                 description: image_tool.description, handler: image_tool.handler)
    judge = Agent::ToolAuthorization.method(:decide)
    decide = ->(ctx, text, proposal, &_model) do
      judge.call(ctx, text, proposal) do
        JSON.generate(allow: true, source: nil, omit_flags: [], check_dependency: 'web',
                      image_mode: 'create', image_text_deliverable: true)
      end
    end

    url = 'https://museum-example.org/report'
    fact = 'По данным museum-example.org, выставка открылась в пятницу.'
    citations = [{ 'source' => url, 'quote' => 'Выставка открылась в пятницу.' }]
    answer = "Музей открыл выставку в пятницу. [Отчёт](#{url})"
    runner = build_runner(text: 'Проанализируй доклад и нарисуй иллюстрацию.', user: @user, message_id: 45)
    runner.send(:record_page, url, 'Выставка открылась в пятницу.')
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_image', { 'prompt' => fact }),
      JSON.generate(ready: true, citation_ids: [1]),
      anthropic_text(answer)
    )
    reply = Agent::ToolAuthorization.stub(:decide, decide) { runner.run }
    task = BackgroundTask.where(chat_id: 100, task_type: 'image_generate').sole
    assert_equal 'pending', task.status
    assert_equal false, task.params_hash['edit_intended']
    assert_equal fact, task.params_hash['verified_brief']
    assert_equal citations, task.params_hash['verified_sources']
    assert_equal "#{answer}\n\nЗадача ##{task.id} поставлена в очередь.", reply
    refute_includes FakeGptMaster.calls.last.fetch(:tools).map { |tool| tool[:name] }, 'generate_image'
  end

  def test_missing_dependency_is_repaired_once_and_keeps_real_requirements
    proposal = { name: 'generate_image', check_dependency: true }
    incomplete = { allow: true, source: nil, omit_flags: [] }
    payloads = []
    decision = Agent::ToolAuthorization.decide({}, 'Нарисуй комикс по свежим новостям.', proposal) do |payload|
      payloads << JSON.parse(payload)
      next incomplete.to_json if payloads.one?

      incomplete.merge(prerequisite: 'web').to_json
    end
    assert decision.allowed
    assert_equal 'web', decision.prerequisite
    assert_equal payloads.first.fetch('proposed_call'), payloads.last.fetch('proposed_call')
    assert_includes payloads.last.fetch('authorization_feedback'), 'omitted prerequisite'
  end

  def test_prerequisite_repair_cannot_drop_an_explicit_lookup_condition
    condition = 'Если эфир начался'
    request = "#{condition}, поставь песню."
    proposal = { name: 'radio_request', effect: :write }
    incomplete = { allow: true, source: nil, omit_flags: [], lookup_condition: condition }

    [incomplete.merge(prerequisite: 'read'), incomplete.except(:lookup_condition)].each do |retry_verdict|
      attempts = []
      decision = Agent::ToolAuthorization.decide({}, request, proposal) do |payload|
        attempts << JSON.parse(payload)
        (attempts.one? ? incomplete : retry_verdict).to_json
      end
      assert_equal 2, attempts.length
      assert_equal condition, attempts.last.fetch('required_lookup_condition')
      if retry_verdict.key?(:lookup_condition)
        assert decision.allowed
        assert_equal 'read', decision.prerequisite
      else
        refute decision.allowed
        assert_equal :missing_prerequisite, decision.denial_reason
      end
    end
  end

  def test_persistently_missing_dependency_is_not_an_authorization_denial
    Agent::ToolRegistry.register(name: 'generate_image', effect: :paid, description: 'image',
                                 evidence_arguments: %w[prompt], handler: ->(*) { flunk 'unauthorized submission' })
    calls = 0
    FakeGptMaster.tool_decision = ->(*) do
      calls += 1
      JSON.generate(allow: true, source: nil, omit_flags: [], image_mode: 'edit')
    end
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'Измени цвет стены.', 'edit_source' => true }))
    runner = build_runner(text: 'Отредактируй фото, перекрась стену.', user: @user,
                          image: { data: 'test-photo', media_type: 'image/jpeg' })
    assert_equal Agent::ToolAuthorization::INCOMPLETE_REPLY, runner.run
    assert_equal 'authorization_incomplete', runner.last_turn_metrics[:status]
    assert_equal 2, calls
  end

  def test_incomplete_variant_leaves_other_variants_eligible_and_clears_after_recovery
    finished = []
    Agent::ToolRegistry.register(name: 'generate_image', effect: :paid, description: 'image',
                                 evidence_arguments: %w[prompt], handler: ->(args, _) do
      finished << args.fetch('prompt')
      Agent::ToolResult.action(status: 'queued', action: 'generate_image', task_id: 16 + finished.length,
                               task_type: 'image_generate', phase: 'queued', delivery: 'pending',
                               user_text: 'Иллюстрация в очереди.')
    end)
    red = 'сделай фон красным'
    green = 'сделай фон зелёным'
    corrected_red = "#{red}. Сохрани композицию."
    FakeGptMaster.tool_decision = ->(call) do
      prompt = call.dig('arguments', 'prompt')
      decision = { allow: true, source: nil, omit_flags: [], image_mode: 'edit', multiple_instances: true,
                   deliverables: [red, green], deliverable: prompt == green ? green : red }
      decision[:prerequisite] = 'none' if prompt != red
      decision.to_json
    end

    [false, true].each do |recover|
      finished.clear
      prompts = recover ? [red, green, corrected_red] : [red, green]
      turns = prompts.map { |prompt| anthropic_tool_call('generate_image', { 'prompt' => prompt, 'edit_source' => true }) }
      FakeGptMaster.enqueue(*turns, anthropic_text('Ответ по вариантам.'))
      reply = build_runner(text: "Отредактируй фото: #{red}, #{green}.", user: @user,
                           image: { data: 'test-photo', media_type: 'image/jpeg' }).run
      if recover
        assert_equal [green, corrected_red], finished
        refute_includes reply, Agent::ToolAuthorization::INCOMPLETE_REPLY
      else
        assert_equal [green], finished
        assert_includes reply, 'Задача #17 поставлена в очередь.'
        assert_includes reply, Agent::ToolAuthorization::INCOMPLETE_REPLY
      end
    end
  end

  def test_fresh_wan_edit_recovers_incomplete_approval_and_never_uses_old_caption
    require_relative '../lib/image_gen'
    require_relative '../lib/task_runner'
    require_relative '../lib/task_handlers/image_gen_handler'

    requested_edit = 'отредактируй через wan - апскейл изображения, 4k, стены кислотного цвета, волосы как у хиппи, дух 70x'
    renderer_prompt = 'Повысь разрешение изображения до 4K. Перекрась стены в кислотные цвета и сделай причёски в стиле хиппи 1970-х.'
    old_caption = 'Добавь на снимок ковбоя с воздушным шаром.'
    image = { data: Base64.strict_encode64('synthetic photo'), media_type: 'image/jpeg' }
    history = [{ id: 45, role: 'bot', photo: true, msg: old_caption }].to_json
    Message.create!(chat_id: 100, message_id: 45, role: 'bot', body: old_caption, attachment_photo_file_id: 'photo-45')
    model_id = 'alibaba/wan-2.7/image-edit'
    stub_settings!(auth: {}, image_gen: { 'models' => { 'wan-2.7' => { 'provider' => 'atlas', 'edit' => model_id } } })
    Agent::ToolRegistry.register(**@saved_tools.find { |tool| tool.name == 'generate_image' }.to_h)
    verdicts = [
      { allow: true, source: 45, omit_flags: [], image_mode: 'edit' },
      { allow: true, source: nil, omit_flags: [], image_mode: 'edit', prerequisite: 'none' }
    ]
    FakeGptMaster.tool_decision = ->(*) { verdicts.shift.to_json }
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', {
      'prompt' => "#{renderer_prompt} #{old_caption}", 'edit_source' => true,
      'model' => 'wan-2.7', 'source_message_ids' => [45]
    }), anthropic_text('Редактирование поставлено в очередь.'))
    reply = build_runner(text: requested_edit, user: @user, message_id: 46, reply_to_message_id: 45,
                         photo_source_message_id: 45, image: image, context: history).run

    assert_empty verdicts
    assert_match(/Задача #\d+ поставлена в очередь/, reply)
    task = BackgroundTask.where(chat_id: 100, task_type: 'image_generate').sole
    assert_includes reply, "##{task.id}"
    assert_equal requested_edit, task.params_hash.fetch('request')
    assert_equal [45], task.params_hash.fetch('input_images').map { |asset| asset.fetch('source_message_id') }
    assert_equal 'wan-2.7', task.params_hash.fetch('model')

    submissions = []
    adapter = Object.new
    adapter.define_singleton_method(:name) { 'atlas' }
    adapter.define_singleton_method(:prompt_template) { |mode| ImageGen::PromptTemplates.for(mode) }
    adapter.define_singleton_method(:synchronous?) { false }
    adapter.define_singleton_method(:submit) { |**payload| submissions << payload; 'fake-wan-job' }
    handler = ImageGenTaskHandler.new
    compose = ->(_task, _params, template, assets) do
      assert_includes template, requested_edit
      refute_includes template, old_caption
      assert_equal [image.fetch(:data)], assets.map { |asset| asset.fetch(:data) }
      @original_gpt_master::CallOutcome.new(status: :ok, text: renderer_prompt)
    end
    ImageGen.stub(:adapter_for, adapter) do
      handler.stub(:compose_image_prompt, compose) { assert_equal :pending, handler.call(task, nil) }
    end
    submitted = submissions.sole
    assert_equal model_id, submitted.fetch(:model)
    assert_equal 1, submitted.fetch(:input_images).size
    assert_equal "#{requested_edit}\n#{renderer_prompt}", submitted.fetch(:prompt)
    refute_includes submitted.fetch(:prompt), old_caption
  end

  def test_redrawing_a_delivered_image_carries_its_adopted_user_brief_to_wan
    require_relative '../lib/image_gen'
    require_relative '../lib/task_runner'
    require_relative '../lib/task_handlers/image_gen_handler'

    previous = 'Нарисуй лису, которая жонглирует двумя зелёными кубиками. Используй Nano Banana 2.'
    request = 'Переделай нормально, используй Wan.'
    caption = 'Добавь галстук и третий кубик.'
    image = { data: Base64.strict_encode64('synthetic photo'), media_type: 'image/jpeg' }
    Message.create!(chat_id: 100, message_thread_id: 7, message_id: 40, role: 'user',
                    user_uid: @user.uid + 100, body: previous)
    Message.create!(chat_id: 100, message_thread_id: 7, message_id: 41, role: 'bot',
                    body: caption, attachment_photo_file_id: 'photo-41', bg_task_external_id: 'old-prediction')
    original = BackgroundTask.create!(chat_id: 100, task_type: 'image_generate', status: 'done',
      delivery_status: 'delivered', external_id: 'old-prediction', created_at: 21.minutes.ago,
      params: { request: previous, origin_message_id: 40, origin_user_id: @user.uid + 100, forum_thread_id: 7,
                delivery_receipt: { message_id: 41 }, prompt: caption }.to_json)
    model_id = 'alibaba/wan-2.7/image-edit'
    stub_settings!(auth: {}, image_gen: { 'models' => {
      'wan-2.7' => { 'provider' => 'atlas', 'edit' => model_id },
      'nano-banana-2' => { 'provider' => 'atlas', 'edit' => 'google/nano-banana-2/edit' }
    } })
    Agent::ToolRegistry.register(**@saved_tools.find { |tool| tool.name == 'generate_image' }.to_h)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], image_mode: 'edit', prerequisite: 'none' }
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_image', { 'prompt' => caption, 'model' => 'nano-banana-2', 'edit_source' => true }),
      anthropic_text('Редактирование поставлено в очередь.')
    )
    reply = build_runner(text: request, user: @user, message_id: 42, reply_to_message_id: 41,
                         photo_source_message_id: 41, image: image, forum_thread_id: 7, forum_chat: true).run
    task = BackgroundTask.where(chat_id: 100, task_type: 'image_generate').where.not(id: original.id).sole
    assert_includes reply, "##{task.id}"
    assert_equal request, task.params_hash.fetch('request')
    assert_equal previous, task.params_hash.fetch('prior_image_brief')
    assert_equal 'wan-2.7', task.params_hash.fetch('model')
    assert_equal [41], task.params_hash.fetch('input_images').map { |asset| asset.fetch('source_message_id') }

    submissions = []
    adapter = Object.new
    adapter.define_singleton_method(:name) { 'atlas' }
    adapter.define_singleton_method(:prompt_template) { |mode| ImageGen::PromptTemplates.for(mode) }
    adapter.define_singleton_method(:synchronous?) { false }
    adapter.define_singleton_method(:submit) { |**payload| submissions << payload; 'fake-wan-job' }
    handler = ImageGenTaskHandler.new
    final_prompt = 'Сохрани сцену с лисой, жонглирующей двумя зелёными кубиками.'
    compose = ->(_task, _params, template, assets) do
      assert_includes template, previous
      assert_includes template, request
      refute_includes template, caption
      assert_equal [image.fetch(:data)], assets.map { |asset| asset.fetch(:data) }
      result = { use_previous_brief: true, prompt: final_prompt }.to_json
      @original_gpt_master::CallOutcome.new(status: :ok, text: result)
    end
    ImageGen.stub(:adapter_for, adapter) do
      handler.stub(:compose_image_prompt, compose) { assert_equal :pending, handler.call(task, nil) }
    end
    assert_equal model_id, submissions.sole.fetch(:model)
    assert_equal "#{request}\n#{final_prompt}", submissions.sole.fetch(:prompt)
    assert task.reload.params_hash.dig('composer', 'prior_brief_adopted')
  end

  def test_prior_image_brief_requires_a_receipt_in_the_replied_topic
    prior = 'Сова держит фонарь.'
    Message.create!(chat_id: 100, message_thread_id: 7, message_id: 40, role: 'user',
                    user_uid: @user.uid, body: prior)
    Message.create!(chat_id: 100, message_thread_id: 7, message_id: 41, role: 'bot',
                    attachment_photo_file_id: 'photo-41', bg_task_external_id: 'old-prediction')
    job_params = { request: prior, origin_message_id: 40, origin_user_id: @user.uid, forum_thread_id: 7,
                   delivery_receipt: { message_id: 41 } }
    job = BackgroundTask.create!(chat_id: 100, task_type: 'image_generate', status: 'done',
                                 delivery_status: 'delivered', external_id: 'old-prediction', params: job_params.to_json)
    context = { chat_id: 100, reply_to_message_id: 41, forum_chat: true, forum_thread_id: 7,
                user_initiated: true, user: @user }
    assert_equal prior, ImageGen::EditSource.prior_request(context)
    assert_nil ImageGen::EditSource.prior_request(context.merge(forum_thread_id: 8))
    assert_nil ImageGen::EditSource.prior_request(context.merge(photo_source_message_id: 42))
    job.update!(params: job_params.merge(delivery_receipt: { message_id: 43 }).to_json)
    assert_nil ImageGen::EditSource.prior_request(context)
  end

  def test_conflicting_or_malformed_dependency_returns_a_denial
    proposal = { name: 'generate_image', check_dependency: true }
    allow = { allow: true, source: nil, omit_flags: [] }
    variants = [
      { prerequisite: 'none', check_dependency: 'web' },
      { check_dependency: true },
      { check_dependency: 'skip' },
      { prerequisite: nil, check_dependency: 'read' }
    ]
    variants.each do |fields|
      decision = Agent::ToolAuthorization.decide({}, 'Нарисуй иллюстрацию.', proposal) { allow.merge(fields).to_json }
      refute decision.allowed
    end
  end

  def test_analysis_survives_two_rejected_illustration_proposals
    scopes = []
    FakeGptMaster.tool_decision = ->(proposal) {
      scopes << proposal['image_operation']
      { allow: false, denial_scope: 'proposal', image_mode: 'create', image_text_deliverable: true }
    }
    Agent::ToolRegistry.register(name: 'generate_image', description: 'image', effect: :paid,
                                 handler: ->(*) { flunk 'unauthorized edit' })
    calls = (1..2).map do |id|
      { id: "image_#{id}", name: 'generate_image', input: { 'prompt' => 'illustration', 'edit_source' => true } }
    end
    answer = 'Из сообщения следует только, что сроки сдвинулись. Причина в нём не указана.'
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), answer)
    runner = build_runner(text: 'Проведи полную аналитику, потом нарисуй иллюстрации.', user: @user)
    assert_equal "#{answer}\n\n#{Agent::Runner::IMAGE_AUTHORIZATION_DENIED}", runner.run
    assert_equal ['edit'], scopes
    assert_equal 'authorization_denied', runner.last_turn_metrics[:status]
    assert_equal :call, FakeGptMaster.calls.last[:method]
  end

  def test_new_illustration_receipt_preserves_independent_analysis
    effects = []
    FakeGptMaster.tool_decision = ->(proposal) {
      effects << proposal['image_operation']
      { allow: true, source: nil, omit_flags: [], image_mode: 'create', image_text_deliverable: true }
    }
    Agent::ToolRegistry.register(name: 'generate_image', description: 'image', effect: :paid,
      handler: ->(args, _) {
        refute args['edit_source']
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 43, task_type: 'image_generate',
                                 user_text: 'Иллюстрация поставлена в очередь.')
      })
    answer = 'Рост заказов опережает выпуск, поэтому сроки поставки увеличиваются.'
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'Схема спроса и предложения' }),
                          anthropic_text(answer))
    runner = build_runner(text: 'Что это означает? Нарисуй иллюстрацию.', user: @user)
    assert_equal "#{answer}\n\nЗадача #43 поставлена в очередь.", runner.run
    assert_equal ['create'], effects
  end

  def test_optional_source_failure_keeps_analysis_if_no_illustration_started
    url = 'https://stats.example.org/report'
    unavailable = 'https://news.example.org/article'
    runner = build_runner(text: 'Проанализируй отчёт и нарисуй иллюстрацию.', user: @user)
    runner.send(:record_search_discovery, 'report', [url, unavailable].map { |link| { link: link } })
    runner.send(:record_page, url, 'Orders increased and deliveries took longer.')
    evidence = runner.instance_variable_get(:@parallel_evidence)
    evidence[['fetch_page', { 'url' => unavailable }]] = Agent::ParallelReads::Outcome.new('offline', nil, true)
    answer = "Заказов стало больше, а сроки доставки увеличились. [Отчёт](#{url})."
    FakeGptMaster.enqueue(anthropic_text("Читай пересказ: #{unavailable}."), answer)
    assert_equal "#{answer}\n\nИллюстрация не запущена.", runner.run
    assert_equal :call, FakeGptMaster.calls.last[:method]
  end

  def test_adopted_image_edit_keeps_its_original_photo
    Message.create!(chat_id: 100, message_id: 40, role: 'bot', attachment_photo_file_id: 'photo')
    Message.create!(chat_id: 100, message_id: 41, role: 'user', user_uid: @user.uid,
                    reply_to_message_id: 40, body: 'Измени цвет фона.')
    Message.create!(chat_id: 100, message_id: 42, role: 'bot', reply_to_message_id: 41, body: 'Не запущено.')
    mode = 'create'
    FakeGptMaster.tool_decision = ->(_) { { allow: true, source: 41, prerequisite: 'none', omit_flags: [], image_mode: mode } }
    started = []
    Agent::ToolRegistry.register(name: 'generate_image', description: 'edit', effect: :paid,
                                 handler: ->(args, ctx) { started << [args['source_message_ids'], ctx[:request_text]]; 'queued' })
    runner = build_runner(text: 'Попробуй ещё раз.', user: @user, reply_to_message_id: 42)
    assert_includes runner.send(:execute_tool, 'generate_image', { 'prompt' => 'Измени цвет фона.' }), 'новую иллюстрацию'
    assert_empty started

    mode = 'edit'
    runner = build_runner(text: 'Попробуй ещё раз.', user: @user, reply_to_message_id: 42)
    assert_includes runner.send(:execute_tool, 'generate_image', {'source_message_ids' => [39]}), '#40'
    assert_empty started
    assert_equal 'queued', runner.send(:execute_tool, 'generate_image', {'prompt' => 'Измени цвет фона.'})
    assert_equal [[[40], "Измени цвет фона.\nПопробуй ещё раз."]], started

    runner = build_runner(text: 'Сделай по предыдущему описанию.', user: @user, reply_to_message_id: 42,
                          photo_source_message_id: 42, image: { data: 'test-photo', media_type: 'image/jpeg' })
    assert_equal 'queued', runner.send(:execute_tool, 'generate_image', { 'edit_source' => true, 'prompt' => 'Измени цвет фона.' })
    assert_equal [nil, "Измени цвет фона.\nСделай по предыдущему описанию."], started.last
  end

  def test_non_boolean_edit_flag_does_not_send_an_attachment_to_the_image_worker
    stub_settings!(auth: { 'rate_limits' => { 'image' => { 'max' => 3, 'window_minutes' => 20 } } })
    image_tool = @saved_tools.find { |tool| tool.name == 'generate_image' }
    Agent::ToolRegistry.register(name: image_tool.name, effect: image_tool.effect,
                                 description: image_tool.description, handler: image_tool.handler)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], image_mode: 'create', multiple_instances: true }
    runner = build_runner(text: 'Нарисуй иллюстрацию к обсуждению.', user: @user, message_id: 76,
                          image: { data: 'attached', media_type: 'image/jpeg' })

    first = runner.send(:execute_tool, 'generate_image', { 'prompt' => 'Акварель', 'edit_source' => 'false' })
    repeated = runner.send(:execute_tool, 'generate_image', { 'prompt' => 'Пейзаж акварелью' })
    assert_equal first, repeated
    task = BackgroundTask.where(chat_id: 100, task_type: 'image_generate').sole
    assert_equal false, task.params_hash['edit_intended']
    refute task.params_hash.key?('source_message_ids')
    refute task.params_hash.key?('input_images')
  end

  def test_each_requested_ordinary_image_queues_once_even_if_verdict_flags_change
    stub_settings!(auth: { 'rate_limits' => { 'image' => { 'max' => 3, 'window_minutes' => 20 } } })
    cat = 'нарисуй рыжего кота'
    dog = 'нарисуй белого пса'
    image_tool = @saved_tools.find { |tool| tool.name == 'generate_image' }
    Agent::ToolRegistry.register(name: image_tool.name, effect: image_tool.effect,
                                 evidence_arguments: image_tool.evidence_arguments,
                                 description: image_tool.description, handler: image_tool.handler)
    FakeGptMaster.tool_decision = ->(call) {
      first = call.dig('arguments', 'prompt') == 'Рыжий кот'
      { allow: true, source: nil, omit_flags: [], image_mode: 'create', prerequisite: 'none',
        multiple_instances: first, single_result: !first, deliverables: [cat, dog], deliverable: first ? cat : dog }
    }
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'one', name: 'generate_image', input: { 'prompt' => 'Рыжий кот' } },
      { id: 'two', name: 'generate_image', input: { 'prompt' => 'Белый пёс' } }
    ]), anthropic_tool_call('generate_image', { 'prompt' => 'Белый пёс' }), anthropic_text('Обе задачи запущены.'))

    build_runner(text: "#{cat} и #{dog}.", user: @user, message_id: 79).run
    assert_equal 2, BackgroundTask.where(chat_id: 100, task_type: 'image_generate').count
  end

  def test_multiple_illustration_receipts_survive_another_action
    stub_settings!(auth: { 'rate_limits' => { 'image' => { 'max' => 3, 'window_minutes' => 20 } } })
    first = 'нарисуй открытие выставки'
    second = 'нарисуй бесплатный вход'
    FakeGptMaster.tool_decision = ->(call) {
      deliverable = call.dig('arguments', 'prompt').include?('пятницу') ? first : second
      { allow: true, source: nil, omit_flags: [], multiple_instances: true, deliverables: [first, second], deliverable: deliverable,
        image_mode: 'create', image_text_deliverable: true, prerequisite: 'web' }
    }
    image_tool = @saved_tools.find { |tool| tool.name == 'generate_image' }
    Agent::ToolRegistry.register(name: image_tool.name, effect: image_tool.effect, evidence_arguments: image_tool.evidence_arguments,
                                 description: image_tool.description, handler: image_tool.handler)
    Agent::ToolRegistry.register(name: 'task_status', description: 'status', effect: :read,
      handler: ->(*) do
        Agent::ToolResult.action(status: :queued, action: 'compose_song', task_id: 77,
                                 task_type: 'suno_generate', phase: :processing, user_text: 'Песня готовится.')
      end)
    briefs = ['По данным museum-example.org, выставка открылась в пятницу.',
              'По данным museum-example.org, вход на выставку бесплатный.']
    evidence = [JSON.generate(ready: true, citation_ids: [1])]
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'one', name: 'generate_image', input: { 'prompt' => briefs.first } },
      { id: 'two', name: 'generate_image', input: { 'prompt' => briefs.last } },
      { id: 'status', name: 'task_status', input: { 'task_id' => 77 } }
    ]), *(evidence * briefs.size), anthropic_text('Открылась выставка.'))
    runner = build_runner(text: "Объясни новость, #{first}, #{second} и проверь задачу #77.", user: @user, message_id: 79)
    runner.send(:record_page, 'https://museum-example.org/report', 'Выставка открылась в пятницу. Вход бесплатный.')

    reply = runner.run
    tasks = BackgroundTask.where(chat_id: 100, task_type: 'image_generate').order(:id)
    assert_equal briefs, tasks.map { |task| task.params_hash['verified_brief'] }
    assert_includes reply, 'Открылась выставка.'
    tasks.each { |task| assert_includes reply, "Задача ##{task.id} поставлена в очередь." }
    refute_includes reply, 'Иллюстрация не запущена.'
  end

  def test_compound_photo_search_reports_authorization_timeout_in_final_reply
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*) { flunk 'searched' })
    FakeGptMaster.tool_decision = ->(_) { raise Timeout::Error }
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'белка', 'media_type' => 'photo' }),
                          anthropic_text('Уточни, какое фото искать.'))
    reply = build_runner(text: 'Найди фото белки и добавь шляпу', user: @user, message_id: 75).run
    assert_equal Agent::ToolAuthorization::TIMEOUT_REPLY, reply
    assert_empty BackgroundTask.where(chat_id: 100)
  end

  def test_proposal_denial_allows_a_corrected_target
    used = []
    FakeGptMaster.tool_decision = ->(proposal) {
      if proposal['arguments']['title'] == 'B'
        { allow: true, source: nil, omit_flags: [] }
      else
        { allow: false, denial_scope: 'proposal' }
      end
    }
    Agent::ToolRegistry.register(name: 'publish_card', description: 'publish', handler: ->(args, _) { used << args['title']; 'done' })
    runner = build_runner(text: 'Опубликуй B.', user: @user)
    assert_equal Agent::ToolAuthorization::DENIAL, runner.send(:execute_tool,'publish_card',{'title'=>'A'})
    runner.send(:execute_tool,'publish_card',{'title'=>'B'})
    assert_equal ['B'], used
  end

  def test_denied_queued_search_does_not_suppress_an_authorized_action_in_the_same_batch
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    actions = []
    Agent::ToolRegistry.register(name: 'publish_card', description: 'publish', handler: ->(*) { actions << 1; 'done' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*) { flunk 'synchronous search' })
    FakeGptMaster.tool_decision = ->(p) {
      p['name'] == 'google_search' ? {allow: false, denial_scope: 'tool'} : {allow: true, source: nil, omit_flags: []}
    }
    FakeGptMaster.enqueue(anthropic_multi_tool([
      {id: 'p', name: 'publish_card', input: {}},
      {id: 's', name: 'google_search', input: {'query'=>'лишний поиск','media_type'=>'text'}}
    ]), anthropic_text('Готово.'))
    build_runner(text: 'Опубликуй карточку.', user: @user, message_id: 810).run
    assert_equal [1], actions
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_inline_search_accepts_a_corrected_proposal_on_the_next_iteration
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    executed = []
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search', handler: ->(args, _) {
      executed << args.fetch('query')
      'Нет результатов.'
    })
    FakeGptMaster.tool_decision = ->(p) {
      if p['arguments']['query'] == 'музей Прадо'
        {allow: true, source: nil, omit_flags: []}
      else
        {allow: false, denial_scope: 'proposal'}
      end
    }
    FakeGptMaster.enqueue(*['музей Орсе','музей Прадо'].map { |q|
      anthropic_tool_call('google_search',{'query'=>q,'media_type'=>'text'})
    })
    build_runner(text: 'Найди музей Прадо', user: @user, message_id: 811).run
    assert_equal ['музей Прадо'], executed
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_rejected_compound_photo_and_factual_text_proposals_leave_budget_for_correction
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    executed = []
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search', handler: ->(args, _) {
      executed << args.fetch('query')
      'Нет результатов.'
    })
    [
      ['Найди фото белки и добавь шляпу', 'reference', ['белки', 'белки фото'], 812],
      ['Когда родился Пушкин?', 'text', ['чужая дата', 'другая дата', 'Пушкин дата рождения'], 813]
    ].each do |request, type, queries, id|
      FakeGptMaster.tool_decision = ->(p) {
        p['arguments']['query'] == queries.last ? {allow: true, source: nil, omit_flags: []} : {allow: false, denial_scope: 'proposal'}
      }
      FakeGptMaster.enqueue(*queries.map { |q| anthropic_tool_call('google_search', {'query'=>q,'media_type'=>type}) })
      build_runner(text: request, user: @user, message_id: id).run
      assert_equal [queries.last], executed
      executed.clear
      assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
    end
  end

  def test_a_music_reference_does_not_authorize_an_add_vocals_task
    FakeGptMaster.tool_decision = { allow: false }
    Agent::ToolRegistry.register(name: 'add_vocals', description: 'vocals', handler: ->(*_args) { flunk 'unsolicited task' })
    FakeGptMaster.enqueue(anthropic_tool_call('add_vocals', {}), anthropic_text('Понял структуру канона.'))
    reference = "[Theme Statement] (lead synth enters)\n[Instrumental Bridge] (the canon starts)"

    result = build_runner(text: reference, user: @user, audio: { file_id: 'track', source: :reply }).run

    assert_equal 'Понял структуру канона.', result
    assert_includes FakeGptMaster.calls.last[:messages].inspect, Agent::ToolAuthorization::DENIAL
  end

  def test_video_authorization_preserves_the_requested_reference_mode
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], video_mode: 'reference', video_model: 'wan-3.0' }
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_video', { 'mode' => 'text', 'prompt' => 'Лиса танцует' }, id: 'without-source'),
      -> {
        assert_empty BackgroundTask.where(task_type: 'video_generate')
        anthropic_tool_call('generate_video', { 'mode' => 'reference', 'prompt' => 'Лиса повторяет движение из @Video1',
                                               'source_message_ids' => [41] }, id: 'with-source')
      },
      anthropic_text('Видео уже готово.'),
      anthropic_text('Видео в очереди.')
    )

    reply = build_runner(text: 'Сделай новый ролик, где лиса повторяет движения из этого видео', user: @user,
                         message_id: 42, reply_to_message_id: 41,
                         video_references: { 41 => { video_file_id: 'clip-41', video_file_size: 500 } }).run
    job = BackgroundTask.where(task_type: 'video_generate').sole
    assert_equal 'reference', job.params_hash.fetch('mode')
    assert_equal ['clip-41'], job.params_hash.fetch('video_file_ids')
    refute_includes reply, 'Видео уже готово'
    assert_includes reply, "##{job.id}"
  end

  def test_video_uses_the_authorized_model_instead_of_the_agents_proposal
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    cases = [
      ['Сделай видео с луной', 'seedance-2.5-flash', 'wan-3.0'],
      ['Сделай видео с луной в Seedance', 'wan-3.0', 'seedance-2.5-flash']
    ]
    cases.each_with_index do |(request, proposed, authorized), index|
      FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], video_mode: 'text', video_model: authorized }
      FakeGptMaster.enqueue(
        anthropic_tool_call('generate_video', { 'mode' => 'text', 'model' => proposed, 'prompt' => 'Moon rising' }),
        anthropic_text('Видео в очереди.')
      )

      message_id = 42 + index
      build_runner(text: request, user: @user, message_id: message_id).run
      job = BackgroundTask.where(task_type: 'video_generate', video_request_key: message_id.to_s).sole
      assert_equal authorized, job.params_hash.fetch('model')
      job.update!(created_at: 21.minutes.ago)
    end
  end

  def test_adopted_video_variants_queue_individually_and_report_only_new_jobs
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    Agent::ToolRegistry.register(**@saved_tools.find { |tool| tool.name == 'task_status' }.to_h)
    Chat.create!(chat_id: 100, rate_limits: { 'video' => { 'max' => 2, 'window_minutes' => 10 } }.to_json)
    old = BackgroundTask.create!(chat_id: 100, task_type: 'video_generate', status: 'done',
                                 delivery_status: 'delivered', created_at: 21.minutes.ago)
    variants = ['Лунная станция', 'Солнечный вокзал', 'Снежное депо']
    Message.create!(chat_id: 100, message_id: 40, role: 'user', user_uid: @user.uid, body: 'Предложи варианты')
    Message.create!(chat_id: 100, message_id: 41, role: 'bot', reply_to_message_id: 40, body: variants.join("\n"))
    FakeGptMaster.tool_decision = ->(proposal) do
      if proposal['name'] == 'generate_video'
        title = proposal.dig('arguments', 'prompt')
        anchor = title == 'Солнечный вокзал' ? 'вокзал' : title
        { allow: true, source: 41, multiple_instances: true, omit_flags: [], video_mode: 'text',
          video_model: 'wan-3.0', deliverables: variants.map { |variant| variant == title ? anchor : variant }, deliverable: anchor }
      else
        { allow: true, source: nil, omit_flags: [] }
      end
    end
    calls = variants.map.with_index do |variant, i|
      { id: "video#{i}", name: 'generate_video', input: { 'prompt' => variant, 'mode' => 'text' } }
    end
    FakeGptMaster.enqueue(
      anthropic_multi_tool(calls.first(1)),
      anthropic_text('Первый ролик в очереди.'),
      -> {
        assert_includes JSON.generate(FakeGptMaster.calls.last.fetch(:messages)), 'Ещё не запущены запрошенные варианты'
        anthropic_multi_tool(calls.drop(1))
      },
      anthropic_tool_call('task_status', { 'task_id' => old.id }),
      anthropic_text('Всё запустил.')
    )
    reply = build_runner(text: 'Сгенерируй все варианты', user: @user, message_id: 42, reply_to_message_id: 41).run
    jobs = BackgroundTask.agent_media_for_message(100, 42).to_a
    assert_equal variants.first(2), jobs.map { |job| job.params_hash.fetch('prompt') }
    assert_equal 2, jobs.map(&:video_request_key).uniq.size
    jobs.each { |job| assert_includes reply, "##{job.id}" }
    refute_includes reply, "##{old.id}"
    refute_includes reply, 'Всё запустил'
    assert_includes reply, '2 из 3'
    assert_includes reply, 'Без запуска — Снежное депо.'
    assert_includes reply, 'Лимит видео — 2 за 10 мин.'
    assert_includes reply, 'Следующее видео можно запустить'
  end

  def test_a_later_unresolved_video_mode_keeps_the_accepted_variant_receipt
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    variants = ['Лунная станция', 'Солнечный вокзал']
    FakeGptMaster.tool_decision = ->(proposal) {
      { allow: true, source: nil, multiple_instances: true, omit_flags: [], video_mode: 'text',
        video_model: 'wan-3.0', deliverables: variants, deliverable: proposal.dig('arguments', 'prompt') }
    }
    FakeGptMaster.enqueue(
      anthropic_multi_tool([
        { id: 'a', name: 'generate_video', input: { 'prompt' => variants.first, 'mode' => 'text' } },
        { id: 'b', name: 'generate_video', input: { 'prompt' => variants.last, 'mode' => 'image' } }
      ]),
      anthropic_text('Не удалось.'), anthropic_text('Не получилось.')
    )
    reply = build_runner(text: "Сделай два видео: #{variants.join(' и ')}", user: @user, message_id: 42).run
    job = BackgroundTask.agent_media_for_message(100, 42).sole
    assert_includes reply, "##{job.id}"
    assert_includes reply, '1 из 2'
    assert_includes reply, 'режим для оставшегося видео'
  end

  def test_video_authorization_disables_thinking_and_does_not_repeat_a_timeout
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    checks = []
    FakeGptMaster.tool_decision = ->(proposal) { checks << proposal; raise Timeout::Error }
    first = { 'mode' => 'image', 'source_message_ids' => [41], 'prompt' => 'Animate the photo.' }
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_video', first),
      anthropic_tool_call('generate_video', first.merge('prompt' => 'Bring the still image to life.'))
    )
    constructor = FakeGptMaster.method(:new)
    thinking_options = []
    build_gpt = ->(*args, **options) {
      thinking_options << options.fetch(:extended_thinking, true) if options[:system_prompt] == Agent::ToolAuthorization::PROMPT
      constructor.call(*args, **options)
    }
    runner = build_runner(text: 'Оживи это фото', user: @user, message_id: 42, reply_to_message_id: 41,
                          video_references: { 41 => { image_file_id: 'photo-41' } })

    FakeGptMaster.stub(:new, build_gpt) do
      assert_equal Agent::ToolAuthorization::TIMEOUT_REPLY, runner.run
    end
    assert_equal 1, checks.size
    assert_equal [false], thinking_options
    assert_empty BackgroundTask.where(task_type: 'video_generate')
    assert_equal 'authorization_timeout', runner.last_turn_metrics[:status]
  end

  def test_incomplete_video_model_verdict_is_repaired_before_the_job_is_queued
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    checks = []
    FakeGptMaster.tool_decision = ->(proposal) {
      checks << proposal['name']
      assert_empty BackgroundTask.where(task_type: 'video_generate')
      verdict = { allow: true, source: nil, omit_flags: [], video_mode: 'text' }
      verdict[:video_model] = 'seedance-2.5-flash' if checks.size == 2
      verdict
    }
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_video', { 'mode' => 'text', 'prompt' => 'Moon rising' }),
      anthropic_text('Видео в очереди.')
    )

    build_runner(text: 'Сделай видео с луной в Seedance', user: @user, message_id: 42).run
    assert_equal %w[generate_video generate_video], checks
    assert_equal 'seedance-2.5-flash', BackgroundTask.where(task_type: 'video_generate').sole.params_hash.fetch('model')
  end

  def test_video_reference_prompt_is_revised_for_the_authorized_model
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], video_mode: 'reference',
                                    video_model: 'seedance-2.5-flash' }
    first = { 'mode' => 'reference', 'source_message_ids' => [41], 'prompt' => 'Copy the motion from Video 1.' }
    fixed = first.merge('model' => 'seedance-2.5-flash', 'prompt' => 'Copy the motion from @Video1.')
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_video', first),
      -> {
        assert_empty BackgroundTask.where(task_type: 'video_generate')
        assert_includes JSON.generate(FakeGptMaster.calls.last.fetch(:messages)), 'model=seedance-2.5-flash'
        anthropic_tool_call('generate_video', fixed)
      },
      anthropic_text('Видео в очереди.')
    )

    build_runner(text: 'В Seedance сделай новый ролик с такими же движениями', user: @user,
                 message_id: 42, reply_to_message_id: 41,
                 video_references: { 41 => { video_file_id: 'clip-41' } }).run
    params = BackgroundTask.where(task_type: 'video_generate').sole.params_hash
    assert_equal ['seedance-2.5-flash', 'Copy the motion from @Video1.', ['clip-41']],
                 params.values_at('model', 'prompt', 'video_file_ids')
  end

  def test_video_recovers_correct_mode_when_original_proposal_is_denied
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    load File.expand_path('../lib/agent/tools/video_gen.rb', __dir__)
    checked_modes = []
    FakeGptMaster.tool_decision = ->(proposal) {
      checked_modes << proposal.dig('arguments', 'mode')
      allowed = checked_modes.last == 'reference'
      { allow: allowed, source: nil, omit_flags: [], denial_scope: 'proposal', video_mode: 'reference', video_model: 'wan-3.0' }
    }
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_video', { 'mode' => 'image', 'prompt' => 'A group plays on stage',
                                             'source_message_ids' => [41] }, id: 'wrong-mode'),
      -> {
        assert_empty BackgroundTask.where(task_type: 'video_generate')
        assert_includes JSON.generate(FakeGptMaster.calls.last.fetch(:messages)), 'mode=reference'
        anthropic_text('Видео не запустилось.')
      },
      -> {
        assert_empty BackgroundTask.where(task_type: 'video_generate')
        assert_includes JSON.generate(FakeGptMaster.calls.last.fetch(:messages).last), 'mode=reference'
        anthropic_multi_tool([
          { id: 'with-source', name: 'generate_video', input: { 'mode' => 'reference', 'prompt' => 'The group in @Image1 plays on stage',
                                                               'source_message_ids' => [41] } },
          { id: 'late-wrong-mode', name: 'generate_video', input: { 'mode' => 'image', 'prompt' => 'The photo comes to life',
                                                                  'source_message_ids' => [41] } }
        ])
      },
      anthropic_text('Видео уже готово.'),
      anthropic_text('Видео в очереди.')
    )

    reply = build_runner(text: 'Сделай новый ролик, где люди с этого фото играют на концерте', user: @user,
                         message_id: 42, reply_to_message_id: 41,
                         video_references: { 41 => { image_file_id: 'photo-41' } }).run
    job = BackgroundTask.where(task_type: 'video_generate').sole
    assert_equal 'reference', job.params_hash.fetch('mode')
    assert_equal ['photo-41'], job.params_hash.fetch('image_file_ids')
    assert_equal %w[image reference], checked_modes
    refute_includes reply, 'Видео уже готово'
    assert_includes reply, "##{job.id}"
  end

  def test_video_can_use_an_older_clip_selected_from_same_topic_history
    stub_settings!(auth: {}, video_gen: { 'enabled' => true }, image_gen: {
      'providers' => { 'atlas' => { 'api_url' => 'https://atlas.example', 'api_key' => 'fake' } }
    })
    %w[load_messages video_gen].each { |tool| load File.expand_path("../lib/agent/tools/#{tool}.rb", __dir__) }
    Agent::ToolRegistry.register(**@saved_tools.find { |tool| tool.name == 'task_status' }.to_h)
    assert_equal({}, build_runner(text: 'Где видео?', user: @user).send(:task_status_request_args))
    request = 'Найди в этом чате видео с лисой и сделай на его основе ролик'
    Message.create!(chat_id: 100, message_id: 41, role: 'user', body: 'Лиса', attachment_video_file_id: 'clip-41')
    Message.create!(chat_id: 100, message_id: 40, role: 'user', body: 'Другая лиса', message_thread_id: 9,
                    attachment_video_file_id: 'clip-40')
    Message.create!(chat_id: 100, message_id: 42, role: 'user', body: request)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], video_mode: 'reference', video_model: 'wan-3.0' }
    action = { 'mode' => 'reference', 'prompt' => 'A fox dances like @Video1', 'source_message_ids' => [41] }
    FakeGptMaster.enqueue(
      anthropic_multi_tool([
        { id: 'early-video', name: 'generate_video', input: action },
        { id: 'video-history', name: 'load_messages', input: { 'anchor_id' => 42, 'videos_only' => true } }
      ]),
      -> {
        assert_empty BackgroundTask.where(task_type: 'video_generate')
        call = FakeGptMaster.calls.last
        assert_includes call[:tools].map { |tool| tool[:name] }, 'generate_video'
        history = call[:messages].flat_map { |msg| Array(msg[:content]) }
          .find { |block| block.is_a?(Hash) && block[:tool_use_id] == 'video-history' }
        assert_equal [[41, true]], JSON.parse(history.fetch(:content)).map { |row| row.values_at('id', 'video') }
        anthropic_tool_call('generate_video', action, id: 'chosen-video')
      },
      anthropic_text('Видео в очереди.')
    )
    build_runner(text: request, user: @user, message_id: 42, forum_chat: true).run
    assert_equal ['clip-41'], BackgroundTask.where(task_type: 'video_generate').sole.params_hash.fetch('video_file_ids')
  end

  def test_explicitly_declining_audio_work_blocks_other_paid_suno_tools
    FakeGptMaster.tool_decision = { allow: false }
    Agent::ToolRegistry.register(name: 'separate_vocals', description: 'split', handler: ->(*_args) { flunk 'unsolicited task' })
    FakeGptMaster.enqueue(anthropic_tool_call('separate_vocals', {}), anthropic_text('Оставляю трек как есть.'))

    result = build_runner(text: 'ничего не делай', user: @user, audio: { file_id: 'track', source: :reply }).run

    assert_equal 'Оставляю трек как есть.', result
    assert_includes FakeGptMaster.calls.last[:messages].inspect, Agent::ToolAuthorization::DENIAL
  end

  def test_brave_does_not_dispatch_a_quoted_photo_search_example
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*_args) { flunk 'ran synchronous search' })
    FakeGptMaster.enqueue(anthropic_text('Find a photo of a cat.'))
    question = 'Переведи на английский «найди фото кота»'
    assert_equal 'Find a photo of a cat.', build_runner(text: question, user: @user, message_id: 76).run
    assert_empty BackgroundTask.where(chat_id: 100, task_type: WebSearch::TASK_TYPE)
  end

  def test_same_turn_public_reference_reaches_the_wan_adapter_once
    require_relative '../lib/image_gen'
    require_relative '../lib/task_runner'
    require_relative '../lib/task_handlers/image_gen_handler'

    model_id = 'alibaba/wan-2.7/image-edit'
    stub_settings!(auth: {}, web_search: { 'enabled' => true, 'api_key' => 'fake' },
                   image_gen: { 'models' => { 'wan-2.7' => { 'provider' => 'atlas', 'edit' => model_id } } })
    load File.expand_path('../lib/agent/tools/google_search.rb', __dir__)
    Agent::ToolRegistry.register(**@saved_tools.find { |tool| tool.name == 'generate_image' }.to_h)
    query = 'белка'
    request = 'Найди референс белки и нарисуй её в шляпе через wan.'
    image_url = 'https://photos.example/squirrel.png'
    bytes = "\x89PNG\r\n\x1a\nvisual fixture".b
    file = Tempfile.new('squirrel-fixture', binmode: true)
    file.write(bytes)
    file.flush
    provider = Minitest::Mock.new
    provider.expect(:search, OpenStruct.new(status: :ok, sources: [{ url: image_url }])) do |q, kind:, deadline:|
      q == query && kind == :photo && deadline > WebSearch.now
    end
    fetcher = Minitest::Mock.new
    fetcher.expect(:image, { tmp: file, mime: 'image/png', link: image_url }) { |url, deadline:| url == image_url && deadline > WebSearch.now }
    FakeGptMaster.tool_decision = ->(proposal) {
      { allow: true, source: nil, omit_flags: [], image_mode: 'edit', image_reference_required: true }
    }
    generate = { 'prompt' => 'Белка в шляпе', 'reference_ids' => ['ref-1'], 'model' => 'wan-2.7' }
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'early-edit', name: 'generate_image', input: generate },
      { id: 'search', name: 'google_search', input: { 'query' => query, 'media_type' => 'reference' } }
    ]), anthropic_tool_call('generate_image', generate), anthropic_tool_call('generate_image', generate),
      anthropic_text('Белка в шляпе.'))
    unrelated = { data: Base64.strict_encode64('unrelated photo'), media_type: 'image/jpeg' }
    runner = build_runner(text: request, user: @user, message_id: 75, image: unrelated,
                          reply_to_message_id: 74, photo_source_message_id: 74, photo_source_present: true)
    result = WebSearch::Provider.stub(:new, provider) do
      WebSearch::PublicFetch.stub(:new, fetcher) { runner.run }
    end
    provider.verify
    fetcher.verify
    refute File.exist?(file.path.to_s)
    task = BackgroundTask.where(chat_id: 100, task_type: 'image_generate').sole
    assert_includes result, "Задача ##{task.id} поставлена в очередь."
    assert_equal '75', task.image_reference_key
    refute task.params_hash.key?('input_images')

    submissions = []
    adapter = Object.new
    adapter.define_singleton_method(:name) { 'atlas' }
    adapter.define_singleton_method(:prompt_template) { |mode| ImageGen::PromptTemplates.for(mode) }
    adapter.define_singleton_method(:synchronous?) { false }
    adapter.define_singleton_method(:submit) { |**params| submissions << params; 'fake-reference-edit' }
    adapter.define_singleton_method(:poll_once) { |_| :retry }
    handler = ImageGenTaskHandler.new
    compose = ->(_task, _params, template, assets) do
      assert_includes template, request
      assert_equal bytes, Base64.strict_decode64(assets.sole.fetch(:data))
      @original_gpt_master::CallOutcome.new(status: :ok, text: generate.fetch('prompt'))
    end
    ImageGen.stub(:adapter_for, adapter) do
      handler.stub(:compose_image_prompt, compose) { assert_equal :pending, handler.call(task, nil) }
      assert_equal :failed, handler.call(task.reload, nil)
    end
    submitted = submissions.sole
    assert_equal model_id, submitted.fetch(:model)
    assert_equal generate.fetch('prompt'), submitted.fetch(:prompt)
    assert_equal bytes, Base64.strict_decode64(submitted.fetch(:input_images).sole.fetch(:data))
  ensure
    file&.close!
  end

  def test_mixed_photo_and_date_question_verifies_the_named_person_only
    runner = build_runner(text: 'Найди фото Пушкина и когда он родился?', user: @user)
    runner.send(:record_text_search, 'Александр Пушкин', [
      { title: 'Пётр Чайковский — дата рождения: 7 мая 1840 года', link: 'https://example.org/other' },
      { title: 'Александр Пушкин — собрание стихотворений', link: 'https://example.org/verse' }
    ])
    refute runner.send(:search_evidence_complete?)
    runner.send(:record_text_search, 'Александр Пушкин дата рождения', [
      { title: 'Александр Пушкин — дата рождения: 6 июня 1799 года', link: 'https://example.org/birth' }
    ])
    assert runner.send(:search_evidence_complete?)
  end

  def test_definitely_rejected_search_links_are_outside_markdown_fences
    link = 'https://example.org/rose.jpg'
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(_args, ctx) {
      ctx[:record_search_fallback_links].call([link])
      'Telegram rejected the images'
    })
    ["```text\n#{link}\n```", "```text\n#{link}", "~~~text\n#{link}"].each do |body|
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'роза', 'media_type' => 'photo' }),
                             anthropic_text(body))
      reply = build_runner(text: 'Найди фото розы', user: @user).run
      assert_match(/\AСсылки на медиа[^\n]*\n#{Regexp.escape(link)}\n\n(?:```|~~~)/, reply)
    end
  end

  def test_unbound_photo_lookup_asks_without_any_model_or_media_call
    assert_match(/Уточни/, build_runner(text: 'Просто погугли фото', user: @user).run)
    assert_empty FakeGptMaster.calls
  end

  def test_photo_lookup_requires_a_media_word
    refute build_runner(text: 'Найди фотосинтез в школьной программе', user: @user).send(:photo_lookup_requested?)
    assert_equal 'Ada Lovelace', build_runner(text: 'Find pictures of Ada Lovelace', user: @user).send(:photo_lookup_subject_text)
  end

  def test_photo_subject_rejects_unrelated_search_and_allows_compound_edit
    runner = build_runner(text: 'Найди фото кота и добавь ему очки', user: @user)
    refute runner.send(:existing_photo_lookup?)
    refute runner.send(:photo_query_matches_subject?, runner.send(:photo_lookup_subject), 'собака')
    assert runner.send(:photo_query_matches_subject?, runner.send(:photo_lookup_subject), 'кот фото')
  end

  def test_untrusted_identity_destinations_in_gfm_are_removed
    runner = build_runner(text: 'привет', user: @user)
    result = runner.send(:sanitize_telegram_identity_links, '[X](<tg://user?id=999>) <tg://user?id=999>\n[x]: tg://user?id=999')
    refute_includes result, 'tg://user?id=999'
    assert_includes result, 'X'
  end

  def test_missing_pixels_override_confident_description
    FakeGptMaster.enqueue(anthropic_text('На фото красная машина.'))
    assert_match(/Не удалось посмотреть фото/, build_runner(text: 'Что на фото?', user: @user, photo_source_present: true).run)
  end

  def test_search_provenance_accepts_short_subject_but_not_generic_overlap
    runner = build_runner(text: 'Проверь ЦБ РФ', user: @user)
    runner.send(:record_text_search, 'ЦБ РФ', [{ title: 'ЦБ РФ', snippet: 'Решение', link: 'https://cbr.ru' }])
    assert runner.instance_variable_get(:@text_search_evidence)
    other = build_runner(text: 'Проверь новости про Марс', user: @user)
    other.send(:record_text_search, 'новости спорта', [{ title: 'Новости спорта', snippet: 'Спорт', link: 'https://example.org' }])
    refute other.instance_variable_get(:@text_search_evidence)
  end

  def test_linked_result_must_itself_contain_requested_financial_subject
    runner = build_runner(text: 'Проверь курс доллара сегодня', user: @user)
    runner.send(:record_text_search, 'доллара футбол', [
      { title: 'Матч', snippet: 'Футбол и голы', link: 'https://example.org' },
      { title: 'Курс доллара', snippet: 'Без ссылки', link: nil }
    ])
    refute runner.instance_variable_get(:@text_search_evidence)
  end

  def test_photo_subject_parses_before_and_after_media_and_discards_instructions
    ['Найди фото кота, не рисуй', 'найди фотографию кота', 'найди кота фото'].each do |text|
      runner = build_runner(text: text, user: @user)
      assert runner.send(:photo_query_matches_subject?, runner.send(:photo_lookup_subject), 'фото кота'), text
    end
    assert_nil build_runner(text: 'найди его фото', user: @user).send(:photo_lookup_subject)
    assert_equal ['земфиры'], build_runner(text: 'найди фотографию Земфиры', user: @user).send(:photo_lookup_subject)
  end

  def test_local_radio_tools_bypass_web_search_requirement
    %w[radio_search radio_request].each do |tool_name|
      Agent::ToolRegistry.register(name: tool_name, description: 'radio', handler: ->(_a, _c) { 'Трек найден' })
      FakeGptMaster.enqueue(anthropic_tool_call(tool_name, { 'query' => 'трек' }), anthropic_text('Трек найден'))
      assert_equal 'Трек найден', build_runner(text: 'найди и поставь трек в нашей библиотеке', user: @user).run
    end
  end

  def test_wrong_status_tool_id_cannot_satisfy_explicit_question
    called = []
    Agent::ToolRegistry.register(name: 'task_status', effect: :read, description: 'status', handler: ->(args, _c) {
      called << args['task_id']
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: args['task_id'],
                               task_type: 'image_generate', phase: :queued, user_text: 'snapshot',
                               display_text: "Задача ##{args['task_id']} в очереди.")
    })
    FakeGptMaster.enqueue(anthropic_tool_call('task_status', { 'task_id' => 73 }), anthropic_text('Статус?'))
    assert_equal 'Задача #42 в очереди.', build_runner(text: 'Какой статус задачи #42?', user: @user).run
    assert_equal [42], called
  end

  def test_other_photo_pixels_do_not_authorize_description_of_missing_reply_photo
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    Agent::ToolRegistry.register(name: 'view_image', description: 'photo', handler: ->(_a, _c) {
      Agent::ToolResult.image(user_text: 'loaded', image: { data: 'image', media_type: 'image/jpeg' })
    })
    FakeGptMaster.enqueue(anthropic_tool_call('view_image', { 'message_id' => 99 }), anthropic_text('На фото кошка.'))
    result = build_runner(text: 'Что на фото?', user: @user, photo_source_present: true,
                          photo_source_message_id: 41).run
    assert_match(/Не удалось посмотреть фото/, result)
  end

  def test_explicit_historical_photo_requires_its_own_pixels
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    Agent::ToolRegistry.register(name: 'view_image', description: 'photo', handler: ->(_a, _c) {
      Agent::ToolResult.image(user_text: 'loaded', image: { data: 'image', media_type: 'image/jpeg' })
    })
    ['no tool', 'wrong image'].each do |variant|
      responses = variant == 'no tool' ? [anthropic_text('На фото кошка.')] :
        [anthropic_tool_call('view_image', { 'message_id' => 99 }), anthropic_text('На фото кошка.')]
      FakeGptMaster.enqueue(*responses)
      result = build_runner(text: 'Что на фото в сообщении #42?', user: @user).run
      assert_match(/Не удалось посмотреть фото/, result, variant)
    end
    FakeGptMaster.enqueue(anthropic_tool_call('view_image', { 'message_id' => 42 }), anthropic_text('На фото кошка.'))
    assert_equal 'На фото кошка.', build_runner(text: 'Что на фото в сообщении #42?', user: @user).run
  end

  def test_coordinated_photo_subjects_cannot_be_dropped
    runner = build_runner(text: 'найди фото Земфиры и Ренаты', user: @user)
    subject = runner.send(:photo_lookup_subject)
    refute runner.send(:photo_query_matches_subject?, subject, 'Земфиры')
    assert runner.send(:photo_query_matches_subject?, subject, 'фото Земфиры и Ренаты')
    assert runner.send(:existing_photo_lookup?)
    searches = []
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, _c) { searches << args; 'sent' })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Земфира', 'media_type' => 'photo' }), anthropic_text('Фото отправил.'))
    assert_match(/Уточни/, runner.run)
    assert_empty searches
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Земфиры и Ренаты', 'media_type' => 'photo' }), anthropic_text('Фото отправил.'))
    assert_equal 'Фото отправил.', build_runner(text: 'найди фото Земфиры и Ренаты', user: @user).run
    assert_equal 1, searches.size
  end

  def test_factual_search_request_and_linked_evidence_examples
    [
      ['Какие симптомы гриппа?', 'Симптомы гриппа', 'Симптомы гриппа'],
      ['Найди новости о Марсе', 'Новости Марса', 'Новости Марса'],
      ['проверь новости сегодня', 'Новости сегодня', 'Новости сегодня']
    ].each do |request, query, title|
      Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
        ctx[:record_text_search].call(args['query'], [{ title: args['query'], snippet: args['query'], link: 'https://example.org' }])
        args['query']
      })
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => query, 'media_type' => 'text' }), anthropic_text('Проверено по источнику.'))
      assert_equal 'Проверено по источнику.', build_runner(text: request, user: @user).run, request
    end
    FakeGptMaster.enqueue(anthropic_text('Принимайте лекарство.'), anthropic_text('Принимайте лекарство.'))
    assert_match(/Пока не знаю ответа/, build_runner(text: 'Как лечить грипп?', user: @user).run)
  end

  def test_radio_current_history_and_listeners_are_authoritative
    { 'radio_current_track' => 'проверь, что сейчас играет на нашем радио',
      'radio_history' => 'проверь историю треков',
      'radio_listeners' => 'проверь сколько слушателей' }.each do |name, request|
      Agent::ToolRegistry.register(name: name, description: 'radio', handler: ->(_a, _c) { 'Данные радио' })
      FakeGptMaster.enqueue(anthropic_tool_call(name, {}), anthropic_text('Данные радио'))
      assert_equal 'Данные радио', build_runner(text: request, user: @user).run
    end
  end

  def test_direct_cancel_command_cannot_match_a_line_inside_other_text
    message = OpenStruct.new(text: "Объясни, что будет\nбот отмени задачу #42", caption: nil)
    ctx = CommandContext.new(message: message, user: @user, chat_id: 100,
                             cmd: 'бот отмени задачу #42')
    refute Commands::TaskCancel.new(ctx).match?
    message.text = 'бот отмени задачу #41'
    ctx = CommandContext.new(message: message, user: @user, chat_id: 100, cmd: 'бот отмени задачу #42')
    command = Commands::TaskCancel.new(ctx)
    captured = nil
    TaskCancellation.stub(:cancel, ->(**kwargs) { captured = kwargs[:task_id]; { status: :not_found } }) { command.execute }
    assert_equal 41, captured
  end

  def test_direct_watchdog_uses_shared_boundary_aware_model_selection
    assert_nil ImageGen::Catalog.requested_key('Нарисуй swan')
    assert_equal 'gpt-image-2.5-sunburst', ImageGen::Catalog.requested_key('Нарисуй кота в Sunburst')
    seen = nil
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(args, _c) { seen = args; 'queued' })
    runner = build_runner(text: 'Нарисуй swan', user: @user)
    runner.send(:dispatch_direct_image_request)
    refute seen.key?('model')
    build_runner(text: 'Нарисуй кота в Sunburst', user: @user).send(:dispatch_direct_image_request)
    assert_equal 'gpt-image-2.5-sunburst', seen['model']
  end

  def test_medical_paraphrase_uses_linked_entity_bound_search_evidence
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
      ctx[:record_text_search].call(args['query'], [{ title: 'Грипп: лечение и профилактика', snippet: 'Лечение гриппа', link: 'https://example.org' }])
      'results'
    })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'лечение гриппа', 'media_type' => 'text' }), anthropic_text('Источник найден.'))
    assert_equal 'Источник найден.', build_runner(text: 'Как лечить грипп?', user: @user).run
  end

  def test_opening_hours_paraphrase_uses_linked_entity_bound_evidence
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
      ctx[:record_text_search].call(args['query'], [{ title: 'Музей Прадо: часы работы', snippet: 'Часы работы музея Прадо', link: 'https://example.org' }])
      'results'
    })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'часы работы музея Прадо', 'media_type' => 'text' }), anthropic_text('Источник найден.'))
    assert_equal 'Источник найден.', build_runner(text: 'Проверь, когда открывается музей Прадо', user: @user).run
  end

  def test_mixed_medical_and_creative_request_requires_medical_sources
    refute build_runner(text: 'Нарисуй врача, который лечит кота', user: @user).send(:factual_search_required?)
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7,
                               task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кот' }),
                          anthropic_text('Лечите дома.'), anthropic_text('Лечите дома.'))
    result = build_runner(text: 'Как лечить грипп и нарисуй кота', user: @user).run
    assert_includes result, 'Задача #7 поставлена в очередь'
    assert_includes result, 'По лечению у меня нет надёжных данных'
  end

  def test_radio_track_does_not_authorize_festival_ticket_price
    Agent::ToolRegistry.register(name: 'radio_current_track', description: 'radio', handler: ->(_a, _c) { 'Песня' })
    FakeGptMaster.enqueue(anthropic_tool_call('radio_current_track', {}), anthropic_text('Билет стоит 500 рублей.'), anthropic_text('Билет стоит 500 рублей.'))
    assert_match(/Пока не знаю ответа/, build_runner(text: 'Проверь, сколько стоит билет на фестиваль радио сегодня', user: @user).run)
  end

  def test_comma_coordinated_photo_subjects_must_all_be_searched
    searches = []
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, _c) { searches << args; 'sent' })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Земфира', 'media_type' => 'photo' }), anthropic_text('Фото отправил.'))
    assert_match(/Уточни/, build_runner(text: 'найди фото Земфиры, Ренаты и Чулпан', user: @user).run)
    assert_empty searches
  end

  def test_classification_and_comparison_require_all_requested_photo_pixels
    FakeGptMaster.enqueue(anthropic_text('Да, это кошка.'))
    assert_match(/Не удалось посмотреть фото/, build_runner(text: 'Это кошка?', user: @user, photo_source_present: true).run)
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    Agent::ToolRegistry.register(name: 'view_image', description: 'photo', handler: ->(_a, _c) {
      Agent::ToolResult.image(user_text: 'loaded', image: { data: 'image', media_type: 'image/jpeg' })
    })
    request = 'Сравни фото в сообщениях #41 и #42'
    FakeGptMaster.enqueue(anthropic_tool_call('view_image', { 'message_id' => 41 }), anthropic_text('Они похожи.'))
    assert_match(/Не удалось посмотреть фото/, build_runner(text: request, user: @user).run)
    FakeGptMaster.enqueue(anthropic_multi_tool([{ id: 'a', name: 'view_image', input: { 'message_id' => 41 } },
                                               { id: 'b', name: 'view_image', input: { 'message_id' => 42 } }]), anthropic_text('Они похожи.'))
    assert_equal 'Они похожи.', build_runner(text: request, user: @user).run
    FakeGptMaster.enqueue(anthropic_tool_call('view_image', { 'message_id' => 41 }), anthropic_text('Они похожи.'))
    assert_match(/Не удалось посмотреть фото/, build_runner(text: 'Сравни фото #41 и #42', user: @user).run)
  end

  def test_compound_factual_and_image_acknowledges_work_but_does_not_assert_unverified_facts
    ['Проверь курс доллара сегодня и нарисуй кота', 'Проверь, сколько стоит билет в музей Прадо и нарисуй кота'].each do |request|
      Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
      })
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), anthropic_text('Доллар стоит 500 рублей.'), anthropic_text('Доллар стоит 500 рублей.'))
      result = build_runner(text: request, user: @user).run
      assert_includes result, 'Задача #7 поставлена в очередь'
      assert_includes result, 'По второй части ответа пока нет'
      refute_includes result, '500 рублей'
    end
  end

  def test_image_acknowledgement_does_not_claim_prompt_was_rewritten
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    ['Я переписал промпт и поставил в очередь.', 'Задача в очереди. Рисую без лишних деталей.',
     'Задача #7 в очереди, художник уже рисует.'].each do |answer|
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), anthropic_text(answer))
      assert_equal 'Задача #7 поставлена в очередь.', build_runner(text: 'Нарисуй кота', user: @user).run
    end
  end

  def test_generic_image_generation_request_uses_the_canonical_queue_receipt
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 5813,
                               task_type: 'image_generate', user_text: 'В очереди')
    })
    read_calls = 0
    Agent::ToolRegistry.register(name: 'load_messages', effect: :read, description: 'read chat', handler: ->(*) {
      read_calls += 1
      'Контекст чата'
    })
    read = anthropic_tool_call('load_messages', { 'message_id' => 42 }, id: 'read')
    image_tool = anthropic_tool_call('generate_image', { 'prompt' => 'сказочная скумбрия' })
    requests = [
      ['Сгенерируй сказочную скумбрию', [image_tool]],
      ['Сгенерируй сказочную скумбрию', [read, image_tool]],
      ['Сгенерируй сказочную скумбрию с подписью «Расскажи мне сказку»', [image_tool]]
    ]
    requests.each do |request, tool_responses|
      FakeGptMaster.enqueue(*tool_responses,
                            anthropic_text('Таки поставил: **задача #5813**, ваша скумбрия уже в очереди.'))

      assert_equal 'Задача #5813 поставлена в очередь.', build_runner(text: request, user: @user).run
    end
    assert_equal 1, read_calls
  end

  def test_shared_telegram_status_consumes_committed_queue_receipts_without_erasing_answer_text
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, ctx) {
      task = BackgroundTask.enqueue_agent_media!(ctx, task_type: 'image_generate', max_attempts: 6, params: {})
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: task.id,
                               task_type: task.task_type, phase: :queued, user_text: 'Поставил в очередь.')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кошка' }),
                          anthropic_text('Поставил в очередь. Кошки видят лучше человека при слабом свете.'))
    runner = build_runner(text: 'Нарисуй кошку и расскажи, как она видит в темноте', user: @user,
                          message_id: 471, telegram_job_status: {})

    assert_equal 'Кошки видят лучше человека при слабом свете.', runner.telegram_answer(runner.run)
    status = TelegramJobStatus.for_request(100, 471)
    job = status.jobs.sole
    assert_nil job.telegram_status_message_id
    assert_equal '', runner.telegram_answer("Задача ##{job.id} поставлена в очередь.")
    assert_equal 'По Ubuntu: загляни в sources.list.',
                 runner.telegram_answer('По Ubuntu: загляни в sources.list, а картинка в очереди.')
  end

  def test_generic_image_generation_preserves_a_requested_written_answer
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 5813,
                               task_type: 'image_generate', user_text: 'В очереди')
    })
    [' и ', ', а потом ', ' после этого ', ' и ещё '].each do |separator|
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'сказочная скумбрия' }),
                            anthropic_text('Задача #5813 в очереди. Серебро на хвосте, море на листе.'))
      request = "Сгенерируй сказочную скумбрию#{separator}напиши короткий стих"

      assert_includes build_runner(text: request, user: @user).run, 'Серебро на хвосте, море на листе.', request
    end
  end

  def test_mid_turn_correction_keeps_a_queued_action_without_running_another_tool
    require_relative '../lib/telegram_reply_progress'
    turn = TelegramReplyControls::Turn.new(nil)
    progress = TelegramReplyProgress.new(api: nil, chat_id: 100, message_id: 15, thread_id: nil, turn: turn)
    calls = 0
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*) {
      calls += 1
      turn.correct('Опиши одним предложением, что будет на картинке', force: false)
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 23,
                               task_type: 'image_generate', user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'рыба' }),
                          anthropic_text('На картинке будет серебристая рыба.'))

    result = build_runner(text: 'Сгенерируй картинку с рыбой', user: @user, progress: progress).run

    assert_includes result, 'На картинке будет серебристая рыба.'
    assert_includes result, 'Задача #23'
    assert_equal 1, calls
    assert_empty FakeGptMaster.calls.last.fetch(:tools)
    assert_includes FakeGptMaster.calls.last.fetch(:messages).to_json, 'Опиши одним предложением'
  end

  def test_force_correction_during_authorization_prevents_the_image_job_from_starting
    require_relative '../lib/telegram_reply_progress'
    turn = TelegramReplyControls::Turn.new(nil)
    progress = TelegramReplyProgress.new(api: nil, chat_id: 100, message_id: 15, thread_id: nil, turn: turn)
    jobs = []
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*) { jobs << :queued })
    Agent::ToolRegistry.register(name: 'radio_current_track', effect: :read, description: 'current track',
                                 handler: ->(*) { 'Сейчас играет «Пятница».' })
    FakeGptMaster.tool_decision = ->(_) do
      assert_equal :accepted, turn.correct('Не запускай генерацию', force: true)
      { allow: true, source: nil, omit_flags: [] }
    end
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'track', name: 'radio_current_track', input: {} },
      { id: 'image', name: 'generate_image', input: { 'prompt' => 'рыба' } }
    ]), anthropic_text('Генерация не запущена.'))

    result = build_runner(text: 'Сгенерируй картинку с рыбой', user: @user, progress: progress).run

    assert_equal 'Генерация не запущена.', result
    assert_empty jobs
    correction_messages = FakeGptMaster.calls.last.fetch(:messages)
    assistant_index = correction_messages.rindex { |message| message[:role] == 'assistant' }
    results = correction_messages.drop(assistant_index + 1).flat_map { |message| message.fetch(:content) }
                                 .select { |block| block[:type] == 'tool_result' }
                                 .to_h { |block| block.values_at(:tool_use_id, :content) }
    assert_equal %w[track image], results.keys
    assert_equal 'Сейчас играет «Пятница».', results.fetch('track')
    assert_includes results.fetch('image'), 'Вызов прерван'
  end

  def test_correction_after_grounded_image_keeps_corrected_text_and_queue_receipt
    turn = TelegramReplyControls::Turn.new(nil)
    progress = TelegramReplyProgress.new(api: nil, chat_id: 100, message_id: 15, thread_id: nil, turn: turn)
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', effect: :paid,
                                 evidence_arguments: %w[prompt], handler: ->(*) do
      assert_equal :accepted, turn.correct('Скажи, когда открылась выставка.', force: false)
      Agent::ToolResult.action(status: 'queued', action: 'generate_image', task_id: 17,
                               task_type: 'image_generate', delivery: 'pending', user_text: 'Иллюстрация в очереди.')
    end)
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], prerequisite: 'web', single_result: true }
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'The exhibition opened Friday.' }),
                          JSON.generate(ready: true, citation_ids: [1]), anthropic_text('Открылась в пятницу.'))
    runner = build_runner(text: 'Research the exhibition and draw it', user: @user, message_id: 15, progress: progress)
    runner.send(:record_page, 'https://museum.example/report', 'The exhibition opened Friday.')

    reply = runner.run
    assert_includes reply, 'Открылась в пятницу.'
    assert_includes reply, 'Задача #17 поставлена в очередь.'
  end

  def test_corrected_reply_rejects_recalled_facts_removed_during_the_correction
    require_relative '../lib/telegram_reply_progress'
    turn = TelegramReplyControls::Turn.new(nil)
    progress = TelegramReplyProgress.new(api: nil, chat_id: 100, message_id: 15, thread_id: nil, turn: turn)
    question = 'Which nickname did we choose?'
    fact = Knowledge.create!(chat_id: 100, topic: 'name', content: 'Amber Badger', source: 'manual')
    request = HindsightMemory::InlineRequest.new(100, { 'mode' => 'recall', 'question' => question })
    recall = JSON.generate(chat_id: 100, status: 'ok', sources: [[fact.id, Digest::SHA256.hexdigest("name\0Amber Badger")]], answer: fact.content)
    Agent::ToolRegistry.register(name: 'hindsight_recall', effect: :paid, description: 'memory', handler: ->(*) { flunk 'queued async recall' })
    original_response = -> do
      assert_equal :accepted, turn.correct('Ответь короче', force: false)
      anthropic_text(fact.content)
    end
    corrected_response = -> do
      fact.destroy!
      anthropic_text(fact.content)
    end
    FakeGptMaster.enqueue(anthropic_tool_call('hindsight_recall', { 'target' => 'question_subject' }),
                          original_response, corrected_response)

    HindsightMemory.stub(:available_for_lookup?, true) do
      HindsightMemory.stub(:inline_available?, true) do
        HindsightMemory.stub(:inline_request, request) do
          HindsightMemory.stub(:inline_read, recall) do
            result = build_runner(text: question, user: @user, message_id: 15, progress: progress).run
            assert_equal HindsightMemory::MISS, result
          end
        end
      end
    end
    assert_includes FakeGptMaster.calls.last.fetch(:messages).to_json, 'Ответь короче'
    assert_includes FakeGptMaster.calls.last.fetch(:messages).to_json, 'Amber Badger'
  end

  def test_casual_time_references_do_not_trigger_a_search_or_replace_the_reply
    ['Чем займёмся сегодня?', 'Что посоветуешь послушать на этой неделе?', 'Что значит слово search?', 'Почему тебе нравится эта цитата?'].each do |request|
      reply = 'Давай начнём с джаза.'
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(anthropic_text(reply))
      assert_equal reply, build_runner(text: request, user: @user).run
      assert_equal 1, FakeGptMaster.calls.size
    end
  end

  def test_exact_quote_requires_text_evidence
    FakeGptMaster.enqueue(anthropic_text('Вот цитата.'), anthropic_text('Вот цитата.'))
    assert_match(/Точной цитаты у меня нет/, build_runner(text: 'Приведи дословную цитату Пушкина', user: @user).run)
  end

  def test_balance_failure_returns_a_direct_message_or_preserves_a_queued_action
    FakeGptMaster.enqueue(FakeGptMaster::BalanceError.new)
    assert_match(/закончился баланс/, build_runner(text: 'привет', user: @user).run)

    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), FakeGptMaster::BalanceError.new)
    assert_equal 'Задача #7 поставлена в очередь.', build_runner(text: 'Нарисуй кота', user: @user).run
  end

  def test_provider_rejection_reports_the_reason_or_the_existing_receipt
    FakeGptMaster.enqueue(FakeGptMaster::RefusalError.new)
    assert_equal 'Провайдер модели отклонил запрос.', build_runner(text: 'привет', user: @user).run
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 17,
                               phase: :queued, user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'лес' }), FakeGptMaster::RefusalError.new)
    assert_equal 'Задача #17 поставлена в очередь.', build_runner(text: 'Нарисуй лес', user: @user).run
  end

  def test_literary_attribution_cannot_invent_a_direct_quote
    answer = 'Достоевский писал «эта цитата вымышлена».'
    FakeGptMaster.enqueue(anthropic_text(answer), anthropic_text(answer))
    assert_match(/Точной цитаты у меня нет/, build_runner(text: 'Что писал Достоевский про либералов?', user: @user).run)
  end

  def test_quote_must_appear_in_retrieved_excerpt
    runner = build_runner(text: 'Приведи цитату Пушкина', user: @user)
    runner.send(:record_text_search, 'Пушкин Зимнее утро', [{ title: 'Пушкин', snippet: 'Мороз и солнце; день чудесный!', link: 'https://example.org' }])
    refute runner.send(:sourced_quote_reply, 'Пушкин писал «Вымышленная строка».')
    assert_equal "Мороз и солнце; день чудесный!\nhttps://example.org", runner.send(:sourced_quote_reply, 'Борис писал «Мороз и солнце; день чудесный!»')
    refute runner.send(:sourced_quote_reply, 'Пушкин писал что-то о солнце.')
  end

  def test_quote_reply_uses_the_local_sender_even_when_model_names_someone_else
    Agent::ToolRegistry.register(name: 'load_messages', description: 'history', handler: ->(*_) {
      [{ id: 501, thread: 40, role: 'user', who: { username: 'amber' }, msg: 'Лампа погасла.' }].to_json
    })
    FakeGptMaster.enqueue(
      anthropic_tool_call('load_messages', { 'anchor_id' => 501 }),
      anthropic_text('Борис сказал «Лампа погасла.»')
    )
    reply = build_runner(text: 'Процитируй сообщение в чате', user: @user, message_id: 502,
                         forum_thread_id: 40).run
    assert_equal '«Лампа погасла.» (сообщение #501 от amber)', reply
  end

  def test_reported_speech_keeps_the_message_sender_and_the_requested_explanation
    context = [{ id: 501, role: 'user', who: { username: 'amber' },
                 msg: 'Борис написал: «Лампа погасла»' }].to_json
    ['Борис написал «Лампа погасла». Свет выключился.',
     "Борис написал «Лампа погасла».\n\nПояснение: Свет выключился."].each do |draft|
      FakeGptMaster.enqueue(anthropic_text(draft))
      reply = build_runner(text: 'Дай цитату из нашего чата и объясни, что она значит.',
                           user: @user, message_id: 502, context: context).run
      assert_equal "«Лампа погасла» (сообщение #501 от amber)\n\nСвет выключился.", reply
    end
  end

  def test_quote_and_publication_date_are_sourced_independently
    question = 'Приведи цитату Пушкина и скажи, когда она опубликована.'
    draft = "«Лампа погасла».\nОтвет: Опубликовано в 1905 году."
    quote = { title: 'Пушкин', snippet: 'Лампа погасла', link: 'https://example.org/text' }
    date = { title: 'Пушкин', snippet: 'Опубликовано в 1905 году.', link: 'https://example.org/catalog' }

    [[quote, date], [quote], [date]].each do |rows|
      Agent::ToolRegistry.tools.reject! { |tool| tool.name == 'google_search' }
      Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
        ctx[:record_text_search].call(args['query'], rows)
        rows.to_json
      })
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Пушкин', 'media_type' => 'text' }),
                            anthropic_text(draft))
      reply = build_runner(text: question, user: @user).run
      if rows.include?(quote)
        assert_includes reply, "Лампа погасла\nhttps://example.org/text"
      else
        refute_includes reply, 'Лампа погасла'
      end
      if rows.include?(date)
        assert_includes reply, "Опубликовано в 1905 году.\nhttps://example.org/catalog"
      else
        refute_includes reply, '1905'
        assert_includes reply, 'По второй части ответа пока нет.'
      end
    end
  end

  def test_quote_reply_excludes_other_topics_forwards_and_current_request
    rows = [{ id: 501, thread: 41 }, { id: 500, fwd: true }, { id: 502 }].map do |r|
      r.merge(role: 'user', msg: 'Лампа погасла.')
    end
    runner = build_runner(text: 'Процитируй', user: @user, message_id: 502, forum_chat: true,
                          local_chat_lookup: true, context: rows.to_json)
    assert_nil runner.send(:sourced_quote_reply, '«Лампа погасла.»')
  end

  def test_media_search_does_not_verify_question
    ['Найди фото Пушкина и когда он родился?', 'Найди картинку с картой и раскажи в какой округ входит город'].each do |request|
      runner = build_runner(text: request, user: @user)
      assert runner.send(:factual_search_required?), request
      refute runner.send(:search_evidence_complete?), request
    end
  end

  def test_media_request_with_question_mark_only_uses_media_search
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(_args, _) { 'Фото отправлено.' })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'котика', 'media_type' => 'photo' }), anthropic_text('Фото отправлено.'))
    assert_equal 'Фото отправлено.', build_runner(text: 'Найди фото котика?', user: @user).run
    assert_equal 2, FakeGptMaster.calls.size
  end

  def test_image_refusal_still_filters_internal_tool_syntax
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*) { flunk 'must not generate' })
    FakeGptMaster.enqueue(anthropic_text("Не могу нарисовать.\nassistant-to=functions.generate_image"), anthropic_text('Не могу нарисовать.'))
    assert_equal 'Не могу нарисовать.', build_runner(text: 'Нарисуй сцену', user: @user).run
  end

  def test_entity_inflections_do_not_authorize_different_people
    runner = build_runner(text: 'Проверь новости Иванова', user: @user)
    runner.send(:record_text_search, 'Иваненко', [{ title: 'Новости Иваненко', snippet: 'Иваненко', link: 'https://example.org' }])
    refute runner.instance_variable_get(:@text_search_evidence)
    photo = build_runner(text: 'Найди фото Пушкина', user: @user)
    refute photo.send(:photo_query_matches_subject?, photo.send(:photo_lookup_subject), 'Пушкова')
    assert photo.send(:photo_query_matches_subject?, photo.send(:photo_lookup_subject), 'Пушкин')
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
      ctx[:record_text_search].call(args['query'], [{ title: 'Новости Иваненко', snippet: 'Иваненко', link: 'https://example.org' }])
      'results'
    })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Иваненко', 'media_type' => 'text' }), anthropic_text('Новости подтверждены.'))
    assert_match(/Пока не знаю ответа/, build_runner(text: 'Проверь новости Иванова', user: @user).run)
    media_calls = 0
    Agent::ToolRegistry.tools.reject! { |tool| tool.name == 'google_search' }
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(_a, _c) { media_calls += 1; 'sent' })
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Пушкова', 'media_type' => 'photo' }), anthropic_text('Фото отправил.'))
    assert_match(/Уточни/, build_runner(text: 'Найди фото Пушкина', user: @user).run)
    assert_equal 0, media_calls
  end

  def test_current_price_and_medical_paraphrases_accept_entity_bound_results
    [['Проверь, сколько сейчас стоит доллар', 'курс доллара', 'Курс доллара США сегодня'],
     ['Как вылечить грипп?', 'лечение гриппа', 'Грипп: лечение и профилактика']].each do |request, query, title|
      Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
        ctx[:record_text_search].call(args['query'], [{ title: title, snippet: title, link: 'https://example.org' }])
        'results'
      })
      Agent::ToolRegistry.register(name: 'fetch_page', description: 'page', handler: ->(args, ctx) {
        ctx[:record_page].call(args['url'], title + ' 73 рубля.')
        'Источник найден.'
      })
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => query, 'media_type' => 'text' }),
                            anthropic_tool_call('fetch_page', { 'url' => 'https://example.org' }), anthropic_text('Источник найден.'))
      assert_equal 'Источник найден.', build_runner(text: request, user: @user).run, request
      Agent::ToolRegistry.tools.reject! { |tool| %w[google_search fetch_page].include?(tool.name) }
    end
  end

  def test_historical_edit_binds_source_on_model_call_and_direct_fallback
    Message.create!(chat_id: 100, message_id: 41, role: 'user', body: 'фото', attachment_photo_file_id: 'file-41')
    captured = []
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(args, ctx) {
      captured << [args, ctx]
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), anthropic_text('Поставил.'))
    assert_match(/задача #7/i, build_runner(text: 'Перерисуй фото из сообщения #41', user: @user).run)
    FakeGptMaster.enqueue(anthropic_text('Не могу.'))
    assert_match(/задача #7/i, build_runner(text: 'Перерисуй фото из сообщения #41', user: @user).run)
    assert_equal 2, captured.size
    captured.each do |args, ctx|
      assert_equal [41], args['source_message_ids']
      assert_equal true, args['edit_source']
      assert_nil ctx[:image]
    end
  end

  def test_historical_edit_missing_photo_never_invokes_generation
    calls = 0
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) { calls += 1; 'queued' })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), anthropic_text('Поставил.'))
    assert_match(/Не удалось найти исходное фото/, build_runner(text: 'Перерисуй фото из сообщения #41', user: @user).run)
    assert_equal 0, calls
    FakeGptMaster.enqueue(anthropic_text('Не могу.'))
    assert_match(/Не удалось найти исходное фото/, build_runner(text: 'Перерисуй фото из сообщения #41', user: @user).run)
    assert_equal 0, calls
  end

  def test_each_factual_clause_needs_its_own_relevant_search_result
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
      title = args['query'].include?('доллар') ? 'Курс доллара сегодня' : 'Новости Марса сегодня'
      ctx[:record_text_search].call(args['query'], [{ title: title, snippet: title, link: args['query'].include?('доллар') ? 'https://example.org/rate' : 'https://example.org/news' }])
      title
    })
    Agent::ToolRegistry.register(name: 'fetch_page', description: 'page', handler: ->(args, ctx) {
      ctx[:record_page].call(args['url'], 'Курс доллара сегодня 73 рубля.')
      'Курс доллара сегодня 73 рубля.'
    })
    request = 'Проверь курс доллара сегодня и расскажи новости Марса'
    ['курс доллара', 'новости Марса'].each do |query|
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => query, 'media_type' => 'text' }), anthropic_text('Уверенный ответ.'))
      assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run)
    end
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'google_search', input: { 'query' => 'курс доллара', 'media_type' => 'text' } },
      { id: 'b', name: 'google_search', input: { 'query' => 'новости Марса', 'media_type' => 'text' } }
    ]), anthropic_tool_call('fetch_page', { 'url' => 'https://example.org/rate' }), anthropic_text('Оба источника найдены.'))
    assert_equal 'Оба источника найдены.', build_runner(text: request, user: @user).run
  end

  def test_entity_match_alone_cannot_authorize_wrong_information_need
    [['Проверь курс доллара сегодня', 'курс доллара', 'Этимология слова доллар'],
     ['Проверь, когда открывается музей Прадо', 'часы работы музея Прадо', 'Коллекция музея Прадо']].each do |request, query, title|
      Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
        ctx[:record_text_search].call(args['query'], [{ title: title, snippet: title, link: 'https://example.org' }])
        title
      })
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => query, 'media_type' => 'text' }), anthropic_text('Всё проверено.'))
      assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run)
      Agent::ToolRegistry.tools.reject! { |tool| tool.name == 'google_search' }
    end
  end

  def test_historical_photo_labels_and_mixed_sources_are_bound_correctly
    Message.create!(chat_id: 100, message_id: 41, role: 'user', body: 'фото', attachment_photo_file_id: 'file-41')
    captured = []
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(args, ctx) {
      captured << [args, ctx]
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    inline = { data: 'inline-bytes', media_type: 'image/jpeg' }
    ['Добавь на фото из сообщения #41 надпись «#2026»',
     'Добавь кота из фото #41 на это прикреплённое фото',
     'Объедини это фото и фото #41'].each do |request|
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => request }), anthropic_text('Поставил.'))
      result = build_runner(text: request, user: @user, image: inline, photo_source_present: true, photo_source_message_id: 100).run
      assert_match(/задача #7/i, result, request)
    end
    assert_equal [[41], [41], [41]], captured.map { |args, _| args['source_message_ids'] }
    assert_nil captured[0][1][:image]
    assert_equal inline, captured[1][1][:image]
    assert_equal inline, captured[2][1][:image]
  end

  def test_unicode_task_ids_always_check_the_requested_task
    looked_up = []
    Agent::ToolRegistry.register(name: 'task_status', effect: :read, description: 'status', handler: ->(args, _ctx) {
      looked_up << args['task_id']
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: args['task_id'], task_type: 'image_generate', phase: :queued,
                               user_text: 'snapshot', display_text: 'Задача #42 в очереди.')
    })
    ['Какой статус задачи 42?', 'Какой статус задачи #42?'].each do |request|
      FakeGptMaster.enqueue(anthropic_text('Проверю.'))
      assert_equal 'Задача #42 в очереди.', build_runner(text: request, user: @user).run
    end
    assert_equal [42, 42], looked_up
  end

  def test_compound_status_and_drawing_does_not_stop_after_status_watchdog
    calls = []
    Agent::ToolRegistry.register(name: 'task_status', effect: :read, description: 'status', handler: ->(args, _ctx) {
      calls << [:status, args['task_id']]
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 42, task_type: 'image_generate', phase: :queued,
                               user_text: 'snapshot', display_text: 'Задача #42 в очереди.')
    })
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      calls << [:draw]
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 77, task_type: 'image_generate', phase: :queued, user_text: 'Картинка поставлена в очередь')
    })
    FakeGptMaster.enqueue(anthropic_text('Проверю.'), anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), anthropic_text('Готово.'))
    result = build_runner(text: 'Какой статус задачи #42 и нарисуй кота', user: @user).run
    assert_equal [[:status, 42], [:draw]], calls
    assert_includes result, 'Задача #42 в очереди.'
    assert_match(/задача #77/i, result)
    calls.clear
    FakeGptMaster.enqueue(anthropic_tool_call('task_status', { 'task_id' => 42 }),
                          anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), anthropic_text('Готово.'))
    result = build_runner(text: 'Какой статус задачи #42 и нарисуй кота', user: @user).run
    assert_equal [[:status, 42], [:draw]], calls
    assert_includes result, 'Задача #42 в очереди.'
    assert_match(/задача #77/i, result)
  end

  def test_existing_photo_search_with_english_negation_never_generates
    count = 0
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) { count += 1; 'queued' })
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(_a, _c) { 'sent' })
    request = "Find a photo of Adele, don't generate an image."
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'Adele' }),
                          anthropic_tool_call('google_search', { 'query' => 'Adele', 'media_type' => 'photo' }),
                          anthropic_text('Photo sent.'))
    assert_equal 'Photo sent.', build_runner(text: request, user: @user).run
    assert_equal 0, count
    FakeGptMaster.enqueue(anthropic_text('🎨 ' + ('x' * 90)),
                          anthropic_tool_call('generate_image', { 'prompt' => 'Adele' }),
                          anthropic_tool_call('google_search', { 'query' => 'Adele', 'media_type' => 'photo' }),
                          anthropic_text('Photo sent.'))
    assert_equal 'Photo sent.', build_runner(text: request, user: @user).run
    assert_equal 0, count
  end

  def test_photo_comparison_requires_both_current_and_historical_pixels
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    Agent::ToolRegistry.register(name: 'view_image', description: 'view', handler: ->(_a, _c) {
      Agent::ToolResult.image(user_text: 'loaded', image: { data: 'history', media_type: 'image/jpeg' })
    })
    request = 'Сравни это фото с фото из сообщения #42'
    FakeGptMaster.enqueue(anthropic_tool_call('view_image', { 'message_id' => 42 }), anthropic_text('Они похожи.'))
    result = build_runner(text: request, user: @user, photo_source_present: true, photo_source_message_id: 41).run
    assert_match(/Не удалось посмотреть фото/, result)
    FakeGptMaster.enqueue(anthropic_tool_call('view_image', { 'message_id' => 42 }), anthropic_text('Они похожи.'))
    result = build_runner(text: request, user: @user, image: { data: 'current', media_type: 'image/jpeg' }, photo_source_present: true, photo_source_message_id: 41).run
    assert_equal 'Они похожи.', result
  end

  def test_factual_sentences_collect_evidence_independently
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(args, ctx) {
      title = args['query'].include?('доллар') ? 'Курс доллара сегодня' : 'Новости Земфиры'
      ctx[:record_text_search].call(args['query'], [{ title: title, snippet: title, link: 'https://example.org' }])
      title
    })
    request = 'Проверь курс доллара. Найди новости Земфиры.'
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'google_search', input: { 'query' => 'курс доллара', 'media_type' => 'text' } },
      { id: 'b', name: 'google_search', input: { 'query' => 'новости Земфиры', 'media_type' => 'text' } }
    ]), anthropic_text('Оба источника найдены.'))
    assert_equal 'Оба источника найдены.', build_runner(text: request, user: @user).run
  end

  def test_attachment_only_edit_discards_model_invented_history_sources
    captured = nil
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(args, ctx) {
      captured = [args, ctx]
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 81, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    image = { data: 'current', media_type: 'image/jpeg' }
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'измени', 'source_message_ids' => [222] }), anthropic_text('Поставил.'))
    result = build_runner(text: 'Измени только это фото', user: @user, image: image, photo_source_present: true, photo_source_message_id: 11).run
    assert_match(/задача #81/i, result)
    refute captured[0].key?('source_message_ids')
    assert_equal true, captured[0]['edit_source']
    assert_equal image, captured[1][:image]
  end

  def test_action_ack_survives_nil_blank_and_unformattable_model_answers
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 81, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    [nil, anthropic_text(''), anthropic_text('assistant-to=generate_image .FullName')].each do |response|
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'кот' }), response)
      runner = build_runner(text: 'Нарисуй кота', user: @user)
      assert_equal 'Задача #81 поставлена в очередь.', runner.run
      assert_equal 0, runner.last_turn_metrics[:corrections]
    end
  end

  def test_missing_photo_cannot_produce_fabricated_ocr
    ['Прочитай надпись на фото', 'Распознай текст', 'Определи объект'].each do |request|
      FakeGptMaster.enqueue(anthropic_text('На фото написано «Открыто».'))
      result = build_runner(text: request, user: @user, photo_source_present: true).run
      assert_match(/Не удалось посмотреть фото/, result)
      refute_includes result, 'Открыто'
    end
  end

  def test_weather_tool_evidence_is_limited_to_its_city_and_clause
    Agent::ToolRegistry.register(name: 'weather', description: 'weather', handler: ->(_args, _ctx) { 'Москва: +7 °C' })
    FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text('В Москве +7 °C.'))
    assert_equal 'В Москве +7 °C.', build_runner(text: 'Какая сегодня погода в Москве?', user: @user).run
    FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text('В Москве +7 °C, доллар стоит 500.'), anthropic_text('В Москве +7 °C, доллар стоит 500.'))
    result = build_runner(text: 'Какая сегодня погода в Москве? Проверь курс доллара.', user: @user).run
    assert_match(/Пока не знаю ответа/, result)
    refute_includes result, '500'
    Agent::ToolRegistry.tools.reject! { |tool| tool.name == 'weather' }
    Agent::ToolRegistry.register(name: 'weather', description: 'weather', handler: ->(_args, _ctx) { 'Санкт-Петербург: +7 °C' })
    FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Санкт-Петербург' }), anthropic_text('В Москве тепло.'), anthropic_text('В Москве тепло.'))
    result = build_runner(text: 'Какая сегодня погода в Москве?', user: @user).run
    assert_match(/Пока не знаю ответа/, result)
  end

  def test_inspection_only_never_enqueues_image_generation
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    start_count = BackgroundTask.where(task_type: 'image_generate').count
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      task = BackgroundTask.create!(task_type: 'image_generate', chat_id: 100, params: '{}')
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: task.id, task_type: 'image_generate', user_text: 'В очереди')
    })
    [nil, { data: 'pixels', media_type: 'image/jpeg' }].each do |image|
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'cat' }), anthropic_text('Не удалось посмотреть.'))
      build_runner(text: 'Что на этом фото?', user: @user, image: image, photo_source_present: true, photo_source_message_id: 11).run
    end
    assert_equal start_count, BackgroundTask.where(task_type: 'image_generate').count
  end

  def test_search_then_edit_needs_a_trusted_reference_even_if_the_tool_claims_success
    Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*_) { 'Референсы: ref-1' })
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(*_) { flunk 'unbound reference queued' })
    generate = { 'prompt' => 'Земфира в очках', 'reference_ids' => ['ref-1'] }
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'Земфира', 'media_type' => 'reference' }),
                          anthropic_tool_call('generate_image', generate))
    result = build_runner(text: 'Найди фото Земфиры и добавь ей очки', user: @user, message_id: 76).run
    assert_includes result, Agent::Runner::IMAGE_REFERENCE_MISSING
    assert_empty BackgroundTask.where(chat_id: 100, task_type: 'image_generate')
  end

  def test_search_and_independent_drawing_remains_allowed
    calls = 0
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      calls += 1
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 81, task_type: 'image_generate', user_text: 'В очереди')
    })
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'лиса' }), anthropic_text('Поставил.'))
    result = build_runner(text: 'Найди фото Земфиры и нарисуй лису', user: @user).run
    assert_equal 1, calls
    assert_match(/задача #81/i, result)
  end

  def test_identical_image_calls_create_only_one_task_in_batch_or_later_iteration
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      task = BackgroundTask.create!(task_type: 'image_generate', chat_id: 100, params: '{}')
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: task.id, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    args = { 'prompt' => 'лиса' }
    start_count = BackgroundTask.where(task_type: 'image_generate').count
    FakeGptMaster.enqueue(anthropic_multi_tool([{ id: 'a', name: 'generate_image', input: args }, { id: 'b', name: 'generate_image', input: args }]), anthropic_text('Поставил.'))
    runner = build_runner(text: 'Нарисуй лису', user: @user)
    result = runner.run
    assert_equal start_count + 1, BackgroundTask.where(task_type: 'image_generate').count
    assert_includes result, "##{BackgroundTask.last.id}"
    start_count += 1
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', args), anthropic_tool_call('generate_image', args), anthropic_text('Поставил.'))
    result = build_runner(text: 'Нарисуй лису', user: @user).run
    assert_equal start_count + 1, BackgroundTask.where(task_type: 'image_generate').count
    assert_includes result, "##{BackgroundTask.last.id}"
  end

  def test_image_dedup_uses_effective_request_and_resolved_model
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      task = BackgroundTask.create!(task_type: 'image_generate', chat_id: 100, params: '{}')
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: task.id, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    start_count = BackgroundTask.where(task_type: 'image_generate').count
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'generate_image', input: { 'prompt' => 'Нарисуй лису' } },
      { id: 'b', name: 'generate_image', input: { 'prompt' => 'ЛИСА' } }
    ]), anthropic_text('Поставил.'))
    result = build_runner(text: 'Нарисуй лису', user: @user).run
    assert_equal start_count + 1, BackgroundTask.where(task_type: 'image_generate').count
    assert_includes result, "##{BackgroundTask.last.id}"
    start_count += 1
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'generate_image', input: { 'prompt' => 'лиса', 'model' => 'wan-2.7' } },
      { id: 'b', name: 'generate_image', input: { 'prompt' => 'лиса', 'model' => 'flux-2-pro' } }
    ]), anthropic_text('Поставил.'))
    build_runner(text: 'Нарисуй лису', user: @user).run
    assert_equal start_count + 2, BackgroundTask.where(task_type: 'image_generate').count
    start_count += 2
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'generate_image', input: { 'prompt' => 'лиса', 'source_message_ids' => [41] } },
      { id: 'b', name: 'generate_image', input: { 'prompt' => 'лиса', 'source_message_ids' => [42] } }
    ]), anthropic_text('Поставил.'))
    build_runner(text: 'Нарисуй лису', user: @user).run
    assert_equal start_count + 2, BackgroundTask.where(task_type: 'image_generate').count
  end

  def test_repeat_media_tool_calls_reuse_ambiguous_and_confirmed_receipts
    calls = []
    Agent::ToolRegistry.register(name: 'google_search', description: 'media', handler: ->(args, _) {
      calls << args.fetch('media_type')
      args['media_type'] == 'gif' ? '[media_delivery status=sent_untracked]' : '[media_delivery status=sent]'
    })
    runner = build_runner(text: 'Покажи паром в двух форматах', user: @user)
    %w[gif photo].each do |kind|
      args = { 'media_type' => kind, 'query' => 'Паром' }
      assert_equal runner.send(:execute_tool, 'google_search', args), runner.send(:execute_tool, 'google_search', args.merge('query' => ' паром '))
    end
    assert_equal %w[gif photo], calls
  end

  def test_brave_snippet_cannot_verify_current_rate_before_page_read
    runner = build_runner(text: 'Проверь курс доллара сегодня', user: @user)
    url = 'https://example.org/rate'
    runner.send(:record_search_discovery, 'курс доллара', [{ title: 'Курс доллара', snippet: 'Курс доллара сегодня 91 рубль', link: url }])
    refute runner.send(:search_evidence_complete?)
    runner.send(:record_page, url, 'Курс доллара сегодня 73 рубля.')
    assert runner.send(:search_evidence_complete?)
    refute_includes runner.instance_variable_get(:@text_search_sources).inspect, '91 рубль'
  end

  def test_posted_search_photo_and_later_reply_use_exact_same_topic_result
    stub_settings!(auth: { 'rate_limits' => { 'image' => { 'max' => 3, 'window_minutes' => 20 } } },
                   image_gen: { 'models' => { 'wan-2.7' => { 'provider' => 'atlas', 'edit' => 'alibaba/wan-2.7/image-edit' } } })
    Agent::ToolRegistry.register(**@saved_tools.find { |tool| tool.name == 'generate_image' }.to_h)
    [41, 42].each do |id|
      Message.create!(chat_id: 100, message_id: id, role: 'bot', body: '[Поиск фото]', attachment_photo_file_id: "photo-#{id}")
    end
    Message.create!(chat_id: 100, message_id: 43, role: 'bot', body: '[Поиск фото]', attachment_photo_file_id: 'photo-43',
                    message_thread_id: 7)
    Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search', handler: ->(args, ctx) {
      next 'unrelated text result' if args['media_type'] == 'text'

      assert_empty ctx.fetch(:record_search_photo_ids).call([43])
      assert_equal %w[ref-1 ref-2], ctx.fetch(:record_search_photo_ids).call([41, 42])
      'Фото найдено и отправлено.'
    })
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], image_mode: 'edit',
                                    image_show_results: true }
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'google_search', input: { 'query' => 'котика', 'media_type' => 'photo' } },
      { id: 'b', name: 'google_search', input: { 'query' => 'обычный текст', 'media_type' => 'text' } }
    ]), anthropic_tool_call('generate_image', { 'prompt' => 'Котик в шляпе', 'reference_ids' => ['ref-2'] }))
    result = build_runner(text: 'Найди и покажи фото котика и добавь шляпу', user: @user, message_id: 80, forum_chat: true).run
    task = BackgroundTask.where(chat_id: 100, image_reference_key: '80').sole
    assert_equal [42], task.params_hash.fetch('source_message_ids')
    assert_equal true, task.params_hash.fetch('forum_chat')
    assert_includes result, "Задача ##{task.id} поставлена в очередь."

    history = [{ id: 42, role: 'bot', msg: '[фото]', photo: true }].to_json
    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'Портрет по этому фото' }))
    build_runner(text: 'Используй это фото как референс и нарисуй портрет.', user: @user, message_id: 81,
                 reply_to_message_id: 42, photo_source_message_id: 42, photo_source_present: true,
                 forum_chat: true, context: history).run
    followup = BackgroundTask.where(chat_id: 100, image_reference_key: '81').sole
    assert_equal [42], followup.params_hash.fetch('source_message_ids')
    assert_equal [42], followup.params_hash.fetch('reference_message_ids')

    FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'Портрет по фото #41' }))
    build_runner(text: 'Нарисуй портрет по фото #41', user: @user, message_id: 82,
                 reply_to_message_id: 42, photo_source_message_id: 42, photo_source_present: true,
                 forum_chat: true, context: history).run
    explicit = BackgroundTask.where(chat_id: 100).last
    assert_equal [41], explicit.params_hash.fetch('source_message_ids')
    assert_nil explicit.image_reference_key
  end

  def test_agent_can_inspect_and_select_chat_photo_references_outside_context
    require_relative '../lib/image_gen'
    require_relative '../lib/task_runner'
    require_relative '../lib/task_handlers/image_gen_handler'
    model_id = 'alibaba/wan-2.7/image-edit'
    stub_settings!(auth: {}, image_gen: { 'models' => { 'wan-2.7' => { 'provider' => 'atlas', 'edit' => model_id } } })
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings'].fetch('agent')
    %w[load_messages view_image].each { |tool| load File.expand_path("../lib/agent/tools/#{tool}.rb", __dir__) }
    Agent::ToolRegistry.register(**@saved_tools.find { |tool| tool.name == 'generate_image' }.to_h)
    Agent::ToolRegistry.register(name: 'google_search', description: 'web', handler: ->(*) { flunk 'chat photo lookup went to the web' })
    request = 'Найди в этом чате фото белки и дорисуй на нём красную шляпу.'
    now = Time.now
    [[100, nil, 31, 'Лес'], [100, nil, 32, 'Парк'], [100, 8, 33, 'Другая тема'], [200, nil, 34, 'Чужой чат']].each do |chat, topic, id, caption|
      Message.create!(chat_id: chat, message_thread_id: topic, message_id: id, role: 'bot', body: caption,
                      attachment_photo_file_id: "chat-photo-#{id}", created_at: now - 60)
    end
    Message.create!(chat_id: 100, message_id: 90, role: 'user', body: request, created_at: now)
    assert_nil ChatContext::LocalLookup.resolve(request, history: '[]', chat_id: 100, message_id: 90)

    lookup = { 'anchor_id' => 90, 'photos_only' => true }
    early = { 'prompt' => 'Белка в красной шляпе', 'source_message_ids' => [31] }
    selected = early.merge('source_message_ids' => [32])
    FakeGptMaster.tool_decision = { allow: true, source: nil, omit_flags: [], image_mode: 'edit' }
    FakeGptMaster.enqueue(
      anthropic_multi_tool([
        { id: 'public', name: 'google_search', input: { 'query' => 'белка', 'media_type' => 'reference' } },
        { id: 'lookup', name: 'load_messages', input: lookup }
      ]),
      -> {
        page = FakeGptMaster.calls.last.fetch(:messages).flat_map { |msg| Array(msg[:content]) }
          .find { |block| block.is_a?(Hash) && block[:tool_use_id] == 'lookup' }
        rows = JSON.parse(page.fetch(:content))
        assert_equal [31, 32], rows.map { |row| row.fetch('id') }
        assert rows.all? { |row| row.fetch('photo') }
        anthropic_multi_tool([
          { id: 'early-edit', name: 'generate_image', input: early },
          { id: 'view-one', name: 'view_image', input: { 'message_id' => 31 } },
          { id: 'view-two', name: 'view_image', input: { 'message_id' => 32 } }
        ])
      },
      -> {
        assert_empty BackgroundTask.where(task_type: 'image_generate')
        vision = FakeGptMaster.calls.last
        assert_equal 'agent_vision', vision.fetch(:setting)
        blocks = vision.fetch(:messages).last.fetch(:content)
        [[31, 'chat-photo-31'], [32, 'chat-photo-32']].each do |id, file_id|
          index = blocks.index { |block| block[:text] == "Фото из сообщения ##{id}:" }
          assert index
          assert_equal file_id, Base64.strict_decode64(blocks[index + 1].dig(:source, :data))
        end
        anthropic_tool_call('generate_image', selected, id: 'selected')
      },
      anthropic_text('Белка в красной шляпе.')
    )

    downloads = []
    download = ->(_api, id, chat_id:) {
      assert_equal 100, chat_id
      downloads << id
      { data: Base64.strict_encode64(id), media_type: 'image/jpeg' }
    }
    api = Object.new
    submissions = []
    adapter = Object.new
    adapter.define_singleton_method(:name) { 'atlas' }
    adapter.define_singleton_method(:prompt_template) { |mode| ImageGen::PromptTemplates.for(mode) }
    adapter.define_singleton_method(:synchronous?) { false }
    adapter.define_singleton_method(:submit) { |**params| submissions << params; 'fake-history-edit' }
    TelegramFile.stub(:download_image, download) do
      reply = build_runner(text: request, user: @user, message_id: 90, forum_chat: true, api: api,
                           reply_to_message_id: 35, photo_source_message_id: 35, photo_source_present: true).run
      assert_match(/задача #\d+/i, reply, FakeGptMaster.calls.last.fetch(:messages).last.inspect)
      task = BackgroundTask.where(chat_id: 100, task_type: 'image_generate').sole
      assert_includes reply.downcase, "задача ##{task.id}"
      assert_equal [32], task.params_hash.fetch('source_message_ids')
      assert_equal true, task.params_hash.fetch('forum_chat')
      compose = ->(*) { @original_gpt_master::CallOutcome.new(status: :ok, text: selected.fetch('prompt')) }
      handler = ImageGenTaskHandler.new
      ImageGen.stub(:adapter_for, adapter) do
        handler.stub(:compose_image_prompt, compose) { assert_equal :pending, handler.call(task, api) }
      end
    end
    assert_equal %w[chat-photo-31 chat-photo-32 chat-photo-32], downloads
    assert_equal model_id, submissions.sole.fetch(:model)
    assert_equal 'chat-photo-32', Base64.strict_decode64(submissions.sole.fetch(:input_images).sole.fetch(:data))
  end

  def test_status_only_nil_and_blank_followups_use_trusted_display
    Agent::ToolRegistry.register(name: 'task_status', effect: :read, description: 'status', handler: ->(_args, _ctx) {
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 42, task_type: 'image_generate', phase: :queued,
                               user_text: 'snapshot', display_text: 'Задача #42 в очереди.')
    })
    [nil, anthropic_text('')].each do |followup|
      FakeGptMaster.enqueue(anthropic_tool_call('task_status', { 'task_id' => 42 }), followup)
      assert_equal 'Задача #42 в очереди.', build_runner(text: 'Какой статус задачи #42?', user: @user).run
    end
  end

  def test_weather_requires_every_city_and_the_requested_horizon
    Agent::ToolRegistry.register(name: 'weather', description: 'weather', handler: ->(args, _ctx) { "#{args['city']}: +7 °C" })
    [['Какая погода в Москве завтра?', 'Завтра +22 °C.'],
     ['Какая сегодня погода в Москве и Казани?', 'В обеих городах +7 °C.']].each do |request, output|
      FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text(output), anthropic_text(output))
      assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run)
    end
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'weather', input: { 'city' => 'Москва' } },
      { id: 'b', name: 'weather', input: { 'city' => 'Казань' } }
    ]), anthropic_text('В обеих городах +7 °C.'))
    assert_equal 'В обеих городах +7 °C.', build_runner(text: 'Какая сегодня погода в Москве и Казани?', user: @user).run
  end

  def test_current_weather_does_not_cover_future_or_partial_multiword_cities
    Agent::ToolRegistry.register(name: 'weather', description: 'weather', handler: ->(args, _ctx) { "#{args['city']}: +7 °C" })
    ['Какая погода в Москве на следующей неделе?', 'Какая погода в Москве в пятницу?', 'Какая погода в Москве через неделю?', 'Какая погода в Москве в следующий вторник?'].each do |request|
      FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text('Будет +7 °C.'), anthropic_text('Будет +7 °C.'))
      assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run, request)
    end
    request = 'Compare the weather in New York and Boston'
    FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'New York' }), anthropic_text('Both are +7 °C.'), anthropic_text('Both are +7 °C.'))
    assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run)
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'weather', input: { 'city' => 'New York' } },
      { id: 'b', name: 'weather', input: { 'city' => 'Boston' } }
    ]), anthropic_text('Both are +7 °C.'))
    assert_equal 'Both are +7 °C.', build_runner(text: request, user: @user).run
  end

  def test_current_weather_does_not_cover_other_time_modifiers
    Agent::ToolRegistry.register(name: 'weather', description: 'weather', handler: ->(args, _ctx) { "#{args['city']}: +7 °C" })
    ['Какая погода через час в Москве?', 'Какая вечером погода в Москве?', 'Какая утром погода в Москве?',
     'Какая ночью погода в Москве?', 'Какая погода в Москве на этой неделе?',
     'Weather in Moscow later?', 'Weather in Moscow tonight?'].each do |request|
      city = request.start_with?('Weather') ? 'Moscow' : 'Москва'
      FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => city }), anthropic_text('Будет +7 °C.'), anthropic_text('Будет +7 °C.'))
      assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run, request)
    end
  end

  def test_weather_comma_city_list_requires_every_city
    Agent::ToolRegistry.register(name: 'weather', description: 'weather', handler: ->(args, _ctx) { "#{args['city']}: +7 °C" })
    request = 'Какая погода в Москве, Казани и Сочи?'
    FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text('Везде +7 °C.'), anthropic_text('Везде +7 °C.'))
    assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run)
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'weather', input: { 'city' => 'Москва' } },
      { id: 'b', name: 'weather', input: { 'city' => 'Казань' } },
      { id: 'c', name: 'weather', input: { 'city' => 'Сочи' } }
    ]), anthropic_text('Везде +7 °C.'))
    assert_equal 'Везде +7 °C.', build_runner(text: request, user: @user).run
    ['Какая сегодня погода в Москве?', 'Какая сейчас погода в Москве?', 'Какая погода в Москве?'].each do |current|
      FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text('В Москве +7 °C.'))
      assert_equal 'В Москве +7 °C.', build_runner(text: current, user: @user).run
    end
  end

  def test_current_weather_modifier_preserves_following_city_and_rejects_noncurrent_tense
    Agent::ToolRegistry.register(name: 'weather', description: 'weather', handler: ->(args, _ctx) { "#{args['city']}: +7 °C" })
    request = 'Какая погода в Москве сейчас и в Казани?'
    FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text('В обоих городах +7 °C.'), anthropic_text('В обоих городах +7 °C.'))
    assert_match(/Пока не знаю ответа/, build_runner(text: request, user: @user).run)
    FakeGptMaster.enqueue(anthropic_multi_tool([
      { id: 'a', name: 'weather', input: { 'city' => 'Москва' } },
      { id: 'b', name: 'weather', input: { 'city' => 'Казань' } }
    ]), anthropic_text('В обоих городах +7 °C.'))
    assert_equal 'В обоих городах +7 °C.', build_runner(text: request, user: @user).run
    ['Какая была погода в Москве?', 'Какая будет погода в Москве?'].each do |question|
      FakeGptMaster.enqueue(anthropic_tool_call('weather', { 'city' => 'Москва' }), anthropic_text('В Москве +7 °C.'), anthropic_text('В Москве +7 °C.'))
      assert_match(/Пока не знаю ответа/, build_runner(text: question, user: @user).run, question)
    end
  end

  def test_image_overflow_rejects_before_any_message_lookup
    called = 0
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      called += 1
      BackgroundTask.create!(task_type: 'image_generate', chat_id: 100, params: '{}')
      'queued'
    })
    original_where = Message.method(:where)
    lookups = 0
    where_spy = ->(*args, **kwargs) { lookups += 1; original_where.call(*args, **kwargs) }
    before = BackgroundTask.where(task_type: 'image_generate').count
    Message.stub(:where, where_spy) do
      [100, 1000].each do |size|
        FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'лиса', 'source_message_ids' => (1..size).to_a }), anthropic_text('Поставил.'))
        assert_match(/Слишком много исходных сообщений/, build_runner(text: 'Нарисуй лису', user: @user).run)
      end
      ids = (1..25).map { |id| "##{id}" }.join(', ')
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => 'лиса' }), anthropic_text('Поставил.'))
      assert_match(/Слишком много исходных сообщений/, build_runner(text: "Перерисуй фото из сообщений #{ids}", user: @user).run)
    end
    assert_equal 0, lookups
    assert_equal 0, called
    assert_equal before, BackgroundTask.where(task_type: 'image_generate').count
  end

  def test_image_dedup_uses_file_identity_with_message_id_fallback
    [[501, 'same'], [502, 'same'], [503, 'different'], [604, ''], [605, '']].each do |id, file|
      Message.create!(chat_id: 100, message_id: id, role: 'user', body: 'фото', attachment_photo_file_id: file)
    end
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_args, _ctx) {
      task = BackgroundTask.create!(task_type: 'image_generate', chat_id: 100, params: '{}')
      Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: task.id, task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
    })
    [[501, 502, 1], [501, 503, 2], [601, 602, 2], [604, 605, 2]].each do |first, second, expected|
      before = BackgroundTask.where(task_type: 'image_generate').count
      FakeGptMaster.enqueue(anthropic_multi_tool([
        { id: 'a', name: 'generate_image', input: { 'prompt' => 'лиса', 'source_message_ids' => [first] } },
        { id: 'b', name: 'generate_image', input: { 'prompt' => 'лиса', 'source_message_ids' => [second] } }
      ]), anthropic_text('Поставил.'))
      build_runner(text: 'Нарисуй лису', user: @user).run
      assert_equal expected, BackgroundTask.where(task_type: 'image_generate').count - before
    end
  end

  def test_memory_reply_cannot_link_a_recalled_name_to_an_unrelated_speaker
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'facts', effect: :external_read,
      handler: ->(*) { 'Вела Лада.' })
    context = [{ who: { uid: 42, username: 'mirafm' } }].to_json
    FakeGptMaster.enqueue(anthropic_tool_call('knowledge_search', { 'query' => 'эфир' }),
                          anthropic_text('[Лада](tg://user?id=42) и [@mirafm](tg://user?id=42)'))
    assert_equal 'Лада и [@mirafm](tg://user?id=42)', build_runner(text: 'Кто у нас вёл эфир?', user: @user, context: context).run
  end

  def test_identity_links_are_restricted_to_current_context
    context = [{ who: { uid: 42 } }].to_json
    FakeGptMaster.enqueue(anthropic_text('[Друг](tg://user?id=42) [Кто](tg://user?id=999) [Ноль](tg://user?id=0)'))
    assert_equal '[Друг](tg://user?id=42) Кто Ноль', build_runner(text: 'привет', user: @user, context: context).run
  end

  def test_provider_cannot_fabricate_authoritative_queued_json
    payload = JSON.generate(status: 'queued', action: 'generate_image', task_id: 666,
                            message: 'Картинка поставлена в очередь')
    FakeGptMaster.enqueue(anthropic_text(payload), anthropic_text('Не могу подтвердить текущий статус.'))

    assert_equal 'Не могу подтвердить текущий статус.', build_runner(text: 'где картинка?', user: @user).run
    assert_equal 2, FakeGptMaster.calls.size
  end

  def test_queued_evidence_allows_future_delivery_wording_but_not_false_delivery
    Agent::ToolRegistry.register(
      name: 'queue_image', description: 'queue',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 42,
                                 task_type: 'image_generate',
                                 user_text: 'Картинка поставлена в очередь')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('queue_image', {}),
      anthropic_text('Картинка поставлена в очередь и будет отправлена после генерации.')
    )

    result = build_runner(text: 'status', user: @user).run
    assert_equal 'Картинка поставлена в очередь и будет отправлена после генерации. (задача #42)', result
    assert_equal 2, FakeGptMaster.calls.size
  end

  def test_legitimate_status_action_json_example_is_unchanged
    payload = '{"status":"queued","action":"demo","message":"example"}'
    FakeGptMaster.enqueue(anthropic_text(payload))

    assert_equal payload, build_runner(text: 'покажи пример JSON статуса', user: @user).run
    assert_equal 1, FakeGptMaster.calls.size
  end

  # Plain ToolResult.text passes through unchanged, no scratchpad write
  def test_plain_tool_result_text_passthrough
    Agent::ToolRegistry.register(
      name: 'plain', description: 'plain',
      handler: ->(_a, _c) { Agent::ToolResult.text('all good') }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('plain', {}),
      anthropic_text('ok')
    )
    build_runner(text: 'go', user: @user, chat_id: 998).run

    second_call = FakeGptMaster.calls[1]
    content = second_call[:messages].last[:content].first[:content]
    assert_equal 'all good', content
    assert_empty Agent::Scratchpad.read(998)['intentions']
  end

  # Two tool_use blocks in one response — both handlers are called in order
  def test_multiple_tools_in_one_response
    call_log = []
    Agent::ToolRegistry.register(name: 'a', description: 'A', handler: ->(_a, _c) { call_log << 'a'; 'a' })
    Agent::ToolRegistry.register(name: 'b', description: 'B', handler: ->(_a, _c) { call_log << 'b'; 'b' })
    FakeGptMaster.enqueue(
      anthropic_multi_tool([
        { id: 'c1', name: 'a', input: {} },
        { id: 'c2', name: 'b', input: {} }
      ]),
      anthropic_text('All done')
    )
    result = build_runner(text: 'go', user: @user).run
    assert_equal %w[a b], call_log
    assert_equal 'All done', result
  end

  # admin_only tool called by member user — returns permission error in tool result
  def test_admin_tool_blocked_for_member
    Agent::ToolRegistry.register(name: 'nuke', description: 'Admin only', handler: ->(_a, _c) { 'boom' }, admin_only: true)
    FakeGptMaster.enqueue(
      anthropic_tool_call('nuke', {}),
      anthropic_text('Denied')
    )
    result = build_runner(text: 'nuke', user: @user).run
    assert_equal 'Denied', result
    # Verify the tool result message contains permission error
    call_raw_calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    last_messages = call_raw_calls.last[:messages]
    tool_result = last_messages.find { |m| m[:role] == 'user' && m[:content].is_a?(Array) && m[:content].any? { |b| b[:type] == 'tool_result' } }
    assert tool_result, 'should have a tool_result message'
    content_str = tool_result[:content].find { |b| b[:type] == 'tool_result' }[:content]
    assert_match(/недостаточно прав/, content_str)
  end

  # admin_only tool called by admin user — handler is executed normally
  def test_admin_tool_allowed_for_admin
    called = false
    Agent::ToolRegistry.register(name: 'nuke', description: 'Admin only', handler: ->(_a, _c) { called = true; 'done' }, admin_only: true)
    admin = admin_user
    FakeGptMaster.enqueue(
      anthropic_tool_call('nuke', {}),
      anthropic_text('Nuked')
    )
    build_runner(text: 'nuke', user: admin).run
    assert called, 'admin tool handler should have been called'
  end

  # API calls a tool name not in registry — tool result contains "unknown tool" error
  def test_unknown_tool_error
    FakeGptMaster.enqueue(
      anthropic_tool_call('nonexistent', {}),
      anthropic_text('ok')
    )
    build_runner(text: 'go', user: @user).run
    call_raw_calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    last_messages = call_raw_calls.last[:messages]
    tool_result = last_messages.flat_map { |m|
      next [] unless m[:role] == 'user' && m[:content].is_a?(Array)
      m[:content].select { |b| b[:type] == 'tool_result' }
    }.first
    assert tool_result
    assert_match(/неизвестный инструмент/, tool_result[:content])
  end

  # Tool handler raises an exception — Runner catches it and returns error fallback
  def test_tool_error_returns_fallback
    Agent::ToolRegistry.register(name: 'bomb', description: 'Boom', handler: ->(_a, _c) { raise 'kaboom' })
    FakeGptMaster.enqueue(
      anthropic_tool_call('bomb', {}),
      anthropic_text('recovered')
    )
    result = build_runner(text: 'go', user: @user).run
    assert_equal 'recovered', result
    tool_result = FakeGptMaster.calls.last[:messages].flat_map { |message|
      Array(message[:content]).select { |block| block.is_a?(Hash) && block[:type] == 'tool_result' }
    }.first
    payload = JSON.parse(tool_result[:content])
    assert_equal 'error', payload['status']
    assert_equal 'tool.bomb', payload['source']
    assert_equal 'kaboom', payload['message']
  end

  # After MAX_ITERATIONS of tool calls, Runner forces a final text-only call
  def test_max_iterations_forced_final
    Agent::ToolRegistry.register(name: 'loop', description: 'Loop', handler: ->(_a, _c) { 'again' })
    responses = Array.new(Agent::Runner::MAX_ITERATIONS) { anthropic_tool_call('loop', {}) }
    responses << 'forced final text'  # for the .call (not call_raw)
    FakeGptMaster.enqueue(*responses)
    result = build_runner(text: 'go', user: @user).run
    assert_equal 'forced final text', result
  end

  # A blank reply on a user turn used to reach deliver as "" and be dropped
  # silently. It gets one more pass WITH tools; the blank assistant turn is not
  # replayed; the nudge is merged into the last user turn (no consecutive user
  # turns on Anthropic).
  def test_blank_user_reply_retries_with_tools
    FakeGptMaster.enqueue(anthropic_text(''), anthropic_text('ответ'))
    result = build_runner(text: 'go', user: @user).run
    assert_equal 'ответ', result
    assert_equal %i[call_raw call_raw], FakeGptMaster.calls.map { |c| c[:method] }
    retry_msgs = FakeGptMaster.calls.last[:messages]
    assert_equal 1, retry_msgs.size, 'no blank assistant turn, no extra user turn'
    assert_includes retry_msgs.last[:content].map { |b| b[:text] }, Agent::Runner::EMPTY_REPLY_NUDGE
  end

  def test_blank_after_output_budget_exhausted_returns_stub_without_retry
    FakeGptMaster.enqueue({ 'content' => [], 'stop_reason' => 'max_tokens' })
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, build_runner(text: 'go', user: @user).run
    assert_equal 1, FakeGptMaster.calls.size
  end

  def test_second_blank_reply_returns_stub
    FakeGptMaster.enqueue(anthropic_text(''), anthropic_text('  '))
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, build_runner(text: 'go', user: @user).run
    assert_equal 2, FakeGptMaster.calls.size
  end

  def test_integrity_gate_rewrites_internal_tool_syntax_once
    Agent::ToolRegistry.register(name: 'remember', description: 'memory', handler: ->(_a, _c) { 'ok' })
    FakeGptMaster.enqueue(
      anthropic_text('remember(note="секрет")'),
      anthropic_text('Запомнил важную деталь.')
    )

    result = build_runner(text: 'запомни', user: @user).run

    assert_equal 'Запомнил важную деталь.', result
    assert_equal 2, FakeGptMaster.calls.size
    assert FakeGptMaster.calls.last[:tools].any?, 'corrective pass keeps tool definitions available'
    correction = FakeGptMaster.calls.last[:messages].last[:content].map { |b| b[:text] }.join
    assert_includes correction, 'внутренний синтаксис'
  end

  def test_integrity_gate_does_not_execute_tool_from_corrective_pass
    executed = false
    Agent::ToolRegistry.register(name: 'remember', description: 'memory', handler: ->(_a, _c) { executed = true; 'ok' })
    FakeGptMaster.enqueue(
      anthropic_text('*internal monologue:* надо вызвать remember(note="x")'),
      anthropic_tool_call('remember', { 'note' => 'x' })
    )

    result = build_runner(text: 'hi', user: @user).run

    refute executed
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, result
    assert_equal 2, FakeGptMaster.calls.size
  end

  def test_corrective_text_passes_through_same_integrity_boundary
    FakeGptMaster.enqueue(
      anthropic_text('<think>first leak</think>'),
      anthropic_text('assistant-to=generate_image .FullNAME')
    )

    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, build_runner(text: 'hi', user: @user).run
    assert_equal 2, FakeGptMaster.calls.size, 'only one corrective pass is allowed'
  end

  def test_integrity_gate_suppresses_invalid_synthetic_output
    FakeGptMaster.enqueue(anthropic_text('.FullName *internal monologue:* secret'))
    result = build_runner(text: 'event', user: @user, user_initiated: false).run
    assert_equal '', result
    assert_equal 1, FakeGptMaster.calls.size
  end

  def test_integrity_gate_blocks_raw_tool_json_in_fence
    Agent::ToolRegistry.register(name: 'echo', description: 'echo', handler: ->(_a, _c) { 'ok' })
    leaked = "```json\n{\"name\":\"echo\",\"arguments\":{\"msg\":\"x\"}}\n```"
    FakeGptMaster.enqueue(anthropic_text(leaked), anthropic_text('Нормальный ответ.'))
    assert_equal 'Нормальный ответ.', build_runner(text: 'hi', user: @user).run
  end

  def test_integrity_gate_blocks_inline_nested_and_array_tool_json
    Agent::ToolRegistry.register(name: 'echo', description: 'echo', handler: ->(_a, _c) { 'ok' })
    leaked = 'Служебное: [{"type":"tool_call","function":{"name":"echo","arguments":"{}"}}].'
    FakeGptMaster.enqueue(anthropic_text(leaked), anthropic_text('Обычный ответ.'))

    assert_equal 'Обычный ответ.', build_runner(text: 'hi', user: @user).run
  end

  def test_integrity_gate_blocks_tag_marker_and_case_bypasses
    [
      '<tool_call>{"name":"echo"}</tool_call>',
      '<think>скрытое рассуждение</think> ответ',
      'analysis: вызываю инструмент',
      'assistant-to=functions.generate_image',
      'user.FullNAME',
      'Internal_Monologue: secret',
    ].each do |leaked|
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(anthropic_text(leaked), anthropic_text('Чистый ответ.'))
      assert_equal 'Чистый ответ.', build_runner(text: 'hi', user: @user).run, leaked
    end
  end

  def test_integrity_gate_blocks_backticked_punctuated_tool_call
    Agent::ToolRegistry.register(name: 'echo', description: 'echo', handler: ->(_a, _c) { 'ok' })
    ['Вот: `echo({"msg":"x"})`', "```text\necho({\"msg\":\"x\"})\n```"].each do |leaked|
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(anthropic_text(leaked), anthropic_text('Готово без внутренностей.'))
      assert_equal 'Готово без внутренностей.', build_runner(text: 'hi', user: @user).run
    end
  end

  def test_unverified_stale_running_claim_is_corrected
    FakeGptMaster.enqueue(
      anthropic_text('Картинка всё ещё в печи, скоро выползет.'),
      anthropic_text('Не могу подтвердить текущий статус картинки.')
    )

    assert_equal 'Не могу подтвердить текущий статус картинки.', build_runner(text: 'где картинка?', user: @user).run
  end

  def test_trusted_task_status_allows_matching_running_claim
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7,
                                 task_type: 'image_generate', phase: :processing,
                                 delivery: :pending, user_text: 'checked')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', { 'task_id' => 7 }),
      anthropic_text('Картинка сейчас генерируется.')
    )

    assert_equal 'Картинка сейчас генерируется. (задача #7)', build_runner(text: 'где картинка?', user: @user).run
  end

  def register_watchdog_task_status(calls, task_id: 42)
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(args, _ctx) {
        calls << args
        Agent::ToolResult.action(status: :queued, action: 'generate_image',
                                 task_id: args['task_id'] || task_id,
                                 task_type: 'image_generate', phase: :processing,
                                 delivery: :pending, user_text: 'checked')
      }
    )
  end

  def test_status_watchdog_checks_explicit_russian_task_id
    calls = []
    register_watchdog_task_status(calls)
    FakeGptMaster.enqueue(
      anthropic_text('Наверное, ещё делается.'),
      anthropic_text('Задача #42 сейчас обрабатывается.')
    )

    runner = build_runner(text: 'Какой статус задачи #42?', user: @user)
    assert_equal 'Задача #42 сейчас обрабатывается.', runner.run
    assert_equal [{ 'task_id' => 42 }], calls
    assert_equal 2, runner.last_turn_metrics[:llm_calls]
    assert_equal 1, runner.last_turn_metrics[:tool_calls]
  end

  def test_status_watchdog_checks_explicit_english_task_id
    calls = []
    register_watchdog_task_status(calls, task_id: 73)
    FakeGptMaster.enqueue(anthropic_text('Probably done.'), anthropic_text('Task #73 is processing.'))

    assert_equal 'Task #73 is processing.',
                 build_runner(text: 'What is the status of task #73?', user: @user).run
    assert_equal [{ 'task_id' => 73 }], calls
  end

  def test_status_watchdog_checks_recent_tasks_without_id
    calls = []
    register_watchdog_task_status(calls)
    FakeGptMaster.enqueue(anthropic_text('Скорее всего готовы.'), anthropic_text('Последняя задача ещё выполняется.'))

    assert_equal 'Последняя задача ещё выполняется. (задача #42)',
                 build_runner(text: 'Покажи прогресс моих последних задач', user: @user).run
    assert_equal [{}], calls
  end

  def test_status_watchdog_ignores_quotes_code_examples_and_history
    calls = []
    register_watchdog_task_status(calls)
    requests = [
      'Что значит «статус задачи #42»?',
      "Покажи пример: `what is the status of task #42?`",
      "Разбери код:\n```text\nstatus of task #42\n```",
      'В истории написано: задача #42 готова?',
      'Переведи "task #42 is done"'
    ]
    requests.each do |request|
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(anthropic_text('Это просто текст.'))
      assert_equal 'Это просто текст.', build_runner(text: request, user: @user).run
    end
    assert_empty calls
  end

  def test_status_watchdog_uses_only_current_request_not_context
    calls = []
    register_watchdog_task_status(calls)
    FakeGptMaster.enqueue(anthropic_text('Привет!'))

    assert_equal 'Привет!', build_runner(text: 'привет', context: 'user: Какой статус задачи #42?', user: @user).run
    assert_empty calls
  end

  def test_status_watchdog_ignores_ordinary_status_and_ready_words
    calls = []
    register_watchdog_task_status(calls)
    ['Напиши статус для соцсетей', 'Ужин готов?', 'Что означает HTTP status 404?'].each do |request|
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(anthropic_text('Обычный ответ.'))
      assert_equal 'Обычный ответ.', build_runner(text: request, user: @user).run
    end
    assert_empty calls
  end

  def test_status_watchdog_does_not_duplicate_model_task_status_call
    calls = []
    register_watchdog_task_status(calls)
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', { 'task_id' => 42 }),
      anthropic_text('Задача #42 сейчас обрабатывается.')
    )

    assert_equal 'Задача #42 сейчас обрабатывается.',
                 build_runner(text: 'Статус задачи #42?', user: @user).run
    assert_equal [{ 'task_id' => 42 }], calls
    assert_equal 2, FakeGptMaster.calls.length
  end

  def test_status_watchdog_does_not_guess_between_multiple_ids
    calls = []
    register_watchdog_task_status(calls)
    FakeGptMaster.enqueue(anthropic_text('Уточни одну задачу.'))

    assert_equal 'Уточни одну задачу.',
                 build_runner(text: 'Какой статус задач #41 и #42?', user: @user).run
    assert_empty calls
  end

  def test_status_watchdog_builds_valid_openai_tool_pair
    original_resolve = FakeGptMaster.method(:resolve_setting)
    FakeGptMaster.define_singleton_method(:resolve_setting) do |_name|
      { api_key: 'fake', api_type: 'openai', api_url: 'http://fake', model: 'deepseek-flash' }
    end
    calls = []
    register_watchdog_task_status(calls)
    FakeGptMaster.enqueue(
      { 'choices' => [{ 'message' => { 'role' => 'assistant', 'content' => 'Probably done.' },
                         'finish_reason' => 'stop' }] },
      { 'choices' => [{ 'message' => { 'role' => 'assistant', 'content' => 'Task #42 is processing.' },
                         'finish_reason' => 'stop' }] }
    )

    assert_equal 'Task #42 is processing.',
                 build_runner(text: 'Where is task #42?', user: @user).run
    history = FakeGptMaster.calls.last[:messages]
    assistant = history.find { |message| message[:role] == 'assistant' }
    tool_result = history.find { |message| message[:role] == 'tool' }
    assert_equal 'task_status', assistant.dig(:tool_calls, 0, :function, :name)
    assert_equal({ 'task_id' => 42 }, JSON.parse(assistant.dig(:tool_calls, 0, :function, :arguments)))
    assert_equal assistant.dig(:tool_calls, 0, :id), tool_result[:tool_call_id]
  ensure
    FakeGptMaster.define_singleton_method(:resolve_setting, original_resolve) if original_resolve
  end

  def test_latest_status_replaces_stale_action_evidence_and_keeps_delivery_distinct
    Agent::ToolRegistry.register(
      name: 'queue_image', description: 'queue',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7,
                                 task_type: 'image_generate', phase: :queued, user_text: 'queued')
      }
    )
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :sent, action: 'generate_image', task_id: 7,
                                 task_type: 'image_generate', phase: :completed,
                                 delivery: :unknown, user_text: 'checked')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('queue_image', {}),
      anthropic_tool_call('task_status', { 'task_id' => 7 }),
      anthropic_text('Картинка уже доставлена в чат.'),
      anthropic_text('Генерация завершена, но доставку подтвердить не могу.')
    )

    result = build_runner(text: 'где картинка?', user: @user).run
    assert_equal 'Генерация завершена, но доставку подтвердить не могу. (задача #7)', result
  end

  def test_award_queue_evidence_is_superseded_by_matching_image_task_status
    Agent::ToolRegistry.register(
      name: 'make_award', description: 'award',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 77,
                                 task_type: 'image_generate', phase: :queued,
                                 delivery: :pending, user_text: 'Награда поставлена в очередь')
      }
    )
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :sent, action: 'generate_image', task_id: 77,
                                 task_type: 'image_generate', phase: :completed,
                                 delivery: :delivered, user_text: 'Награда доставлена')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('make_award', { 'recipient' => '@kat', 'reason' => 'стойкость' }, id: 'award'),
      anthropic_tool_call('task_status', { 'task_id' => 77 }, id: 'status'),
      anthropic_text('Картинка с наградой поставлена в очередь.'),
      anthropic_text('Картинка с наградой уже доставлена.')
    )

    assert_equal 'Картинка с наградой уже доставлена. (задача #77)',
                 build_runner(text: 'Награди @kat и проверь задачу #77', user: @user).run
  end

  def test_exact_old_action_payload_is_rejected_after_fresher_status_for_same_identity
    old_payload = JSON.generate(status: 'queued', action: 'generate_image', task_id: 7,
                                task_type: 'image_generate', phase: 'queued', message: 'queued')
    Agent::ToolRegistry.register(
      name: 'queue_image', description: 'queue',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7,
                                 task_type: 'image_generate', phase: :queued, user_text: 'queued')
      }
    )
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 7,
                                 task_type: 'image_generate', phase: :processing,
                                 delivery: :pending, user_text: 'checked')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('queue_image', {}, id: 'queue'),
      anthropic_tool_call('task_status', { 'task_id' => 7 }, id: 'status'),
      anthropic_text(old_payload),
      anthropic_text('Картинка сейчас генерируется.')
    )

    assert_equal 'Картинка сейчас генерируется. (задача #7)',
                 build_runner(text: 'где картинка?', user: @user).run
    assert_equal 4, FakeGptMaster.calls.size
  end

  def test_no_id_multi_task_status_makes_unnumbered_claim_ambiguous
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(
          status: :sent, action: 'task_status', phase: :completed, delivery: :unknown,
          user_text: 'checked', items: [
            { action: 'generate_image', task_id: 11, task_type: 'image_generate',
              status: 'pending', phase: 'processing', delivery: 'pending' },
            { action: 'generate_image', task_id: 12, task_type: 'image_generate',
              status: 'pending', phase: 'processing', delivery: 'pending' },
          ]
        )
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', {}),
      anthropic_text('Картинка генерируется.'),
      anthropic_text('Не могу однозначно определить, о какой задаче речь.')
    )

    assert_equal 'Не могу однозначно определить, о какой задаче речь. (задачи: #11, #12)',
                 build_runner(text: 'где мои картинки?', user: @user).run
  end

  def test_explicit_task_id_selects_one_item_from_multi_task_status
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(
          status: :sent, action: 'task_status', phase: :completed, delivery: :unknown,
          user_text: 'checked', items: [
            { action: 'generate_image', task_id: 11, task_type: 'image_generate',
              status: 'pending', phase: 'queued', delivery: 'pending' },
            { action: 'generate_image', task_id: 12, task_type: 'image_generate',
              status: 'pending', phase: 'processing', delivery: 'pending' },
          ]
        )
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', {}),
      anthropic_text('Картинка, задача #12, сейчас генерируется.')
    )

    assert_equal 'Картинка, задача #12, сейчас генерируется.',
                 build_runner(text: 'что с задачей #12?', user: @user).run
  end

  def test_cross_type_evidence_cannot_authorize_image_delivery_claim
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(
          status: :sent, action: 'task_status', phase: :completed, delivery: :unknown,
          user_text: 'checked', items: [
            { action: 'generate_image', task_id: 21, task_type: 'image_generate',
              status: 'pending', phase: 'processing', delivery: 'pending' },
            { action: 'compose_song', task_id: 22, task_type: 'suno_generate',
              status: 'done', phase: 'completed', delivery: 'delivered' },
          ]
        )
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', {}),
      anthropic_text('Картинка, задача #22, доставлена.'),
      anthropic_text('Не могу подтвердить доставку картинки.')
    )

    assert_equal 'Не могу подтвердить доставку картинки. (задачи: #21, #22)',
                 build_runner(text: 'где картинка?', user: @user).run
  end

  def test_cover_art_evidence_is_image_only_not_audio
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :sent, action: 'cover_art', task_id: 23,
                                 task_type: 'suno_cover_art', phase: :completed,
                                 delivery: :delivered, user_text: 'checked')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', { 'task_id' => 23 }),
      anthropic_text('Трек, задача #23, доставлен.'),
      anthropic_text('Не могу подтвердить доставку трека.')
    )
    assert_equal 'Не могу подтвердить доставку трека. (задача #23)',
                 build_runner(text: 'где трек?', user: @user).run

    FakeGptMaster.reset!
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', { 'task_id' => 23 }),
      anthropic_text('Картинка, задача #23, доставлена.')
    )
    assert_equal 'Картинка, задача #23, доставлена.',
                 build_runner(text: 'где обложка?', user: @user).run
  end

  def test_mixed_task_claims_bind_each_sentence_to_its_own_id_and_type
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(
          status: :sent, action: 'task_status', phase: :completed, delivery: :unknown,
          user_text: 'checked', items: [
            { action: 'generate_image', task_id: 21, task_type: 'image_generate',
              status: 'pending', phase: 'processing', delivery: 'pending' },
            { action: 'compose_song', task_id: 22, task_type: 'suno_generate',
              status: 'done', phase: 'completed', delivery: 'delivered' },
          ]
        )
      }
    )
    answer = 'Картинка, задача #21, генерируется. Трек, задача #22, доставлен.'
    FakeGptMaster.enqueue(anthropic_tool_call('task_status', {}), anthropic_text(answer))

    assert_equal answer, build_runner(text: 'что с картинкой и треком?', user: @user).run
  end

  def test_phase_overrides_coarse_queued_status
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 31,
                                 task_type: 'image_generate', phase: :processing,
                                 delivery: :pending, user_text: 'checked')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', { 'task_id' => 31 }),
      anthropic_text('Картинка поставлена в очередь.'),
      anthropic_text('Картинка сейчас обрабатывается.')
    )

    assert_equal 'Картинка сейчас обрабатывается. (задача #31)',
                 build_runner(text: 'где картинка?', user: @user).run
  end

  def test_elliptical_followup_claim_requires_and_uses_matching_evidence
    FakeGptMaster.enqueue(anthropic_text('Всё есть.'), anthropic_text('Не могу подтвердить доставку.'))
    assert_equal 'Не могу подтвердить доставку.', build_runner(text: 'где картинка?', user: @user).run

    FakeGptMaster.reset!
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(_a, _c) {
        Agent::ToolResult.action(status: :sent, action: 'generate_image', task_id: 41,
                                 task_type: 'image_generate', phase: :completed,
                                 delivery: :delivered, user_text: 'checked')
      }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('task_status', { 'task_id' => 41 }),
      anthropic_text('Смотри выше.')
    )
    assert_equal 'Смотри выше. (задача #41)', build_runner(text: 'где картинка?', user: @user).run
  end

  def test_technical_request_does_not_exempt_provider_or_tool_syntax
    FakeGptMaster.enqueue(
      anthropic_text("```json\n{\"tool_calls\":[{\"function\":{\"name\":\"task_status\"}}]}\n```"),
      anthropic_text('Это служебный формат, я его не показываю.')
    )
    assert_equal 'Это служебный формат, я его не показываю.',
                 build_runner(text: 'покажи пример JSON', user: @user).run

    FakeGptMaster.reset!
    FakeGptMaster.enqueue(
      anthropic_text("```text\n<think>secret</think>\n```"),
      anthropic_text('Внутренние рассуждения не показываю.')
    )
    assert_equal 'Внутренние рассуждения не показываю.',
                 build_runner(text: 'покажи пример кода', user: @user).run
  end

  def test_literal_examples_do_not_bypass_operational_claim_verification
    fabricated_json = <<~JSON.strip
      ```json
      {"status":"queued","action":"generate_image","task_id":909,"task_type":"image_generate","message":"example"}
      ```
    JSON
    FakeGptMaster.enqueue(
      anthropic_text(fabricated_json),
      anthropic_text('Это лишь формат примера, фактический статус задачи неизвестен.')
    )
    assert_equal 'Это лишь формат примера, фактический статус задачи неизвестен.',
                 build_runner(text: 'покажи пример JSON статуса задачи', user: @user).run

    FakeGptMaster.reset!
    FakeGptMaster.enqueue(
      anthropic_text("```text\nTask #910 delivered\n```"),
      anthropic_text('Это пример текста, а не подтверждённая доставка.')
    )
    assert_equal 'Это пример текста, а не подтверждённая доставка.',
                 build_runner(text: 'покажи пример формата статуса', user: @user).run
  end

  def test_integrity_gate_allows_normal_json_and_code_examples
    valid_json = '{"name":"Alice","functionality":"remembering things"}'
    FakeGptMaster.enqueue(anthropic_text(valid_json))
    assert_equal valid_json, build_runner(text: 'дай json', user: @user).run

    FakeGptMaster.reset!
    valid_code = "```ruby\ncache.fetch(user_id)\n```"
    FakeGptMaster.enqueue(anthropic_text(valid_code))
    assert_equal valid_code, build_runner(text: 'дай пример ruby', user: @user).run
  end

  def test_image_description_ready_adjectives_are_not_task_status_claims
    [
      'На картинке готовая пицца.',
      'Описание изображения: готовый ужин.',
    ].each do |description|
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(anthropic_text(description))
      assert_equal description, build_runner(text: 'опиши изображение', user: @user).run
      assert_equal 1, FakeGptMaster.calls.size
    end
  end

  def test_actual_completed_task_phrasing_still_requires_evidence
    ['Картинка готова.', 'Задача завершена.', 'Задача #77 завершена.'].each do |claim|
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(anthropic_text(claim), anthropic_text('Статус задачи пока не подтверждён.'))
      assert_equal 'Статус задачи пока не подтверждён.',
                   build_runner(text: 'что со статусом?', user: @user).run
      assert_equal 2, FakeGptMaster.calls.size
    end
  end

  def test_integrity_gate_never_leaks_provider_sentinel
    FakeGptMaster.enqueue(anthropic_text('жпт не жпт'), anthropic_text('Сервис временно не ответил.'))
    assert_equal 'Сервис временно не ответил.', build_runner(text: 'hi', user: @user).run
  end

  def test_forced_final_invalid_output_uses_safe_fallback
    Agent::ToolRegistry.register(name: 'loop', description: 'loop', handler: ->(_a, _c) { 'again' })
    responses = Array.new(Agent::Runner::MAX_ITERATIONS) { anthropic_tool_call('loop', {}) }
    responses << '<think>secret</think> .FullNAME'
    FakeGptMaster.enqueue(*responses)

    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, build_runner(text: 'go', user: @user).run
    assert_equal Agent::Runner::MAX_ITERATIONS + 1, FakeGptMaster.calls.size
  end

  # Review finding: a blank reply to a draw directive must still get the
  # generate_image nudge with tools available.
  def test_blank_reply_to_draw_directive_nudges_generate_image
    drawn = false
    Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: ->(_a, _c) { drawn = true; 'в очереди' })
    FakeGptMaster.enqueue(anthropic_text(''), anthropic_tool_call('generate_image', { 'request' => 'кот' }),
                          anthropic_text('Готово'))
    result = build_runner(text: 'нарисуй кота', user: @user).run
    assert drawn, 'generate_image must be reachable after a blank reply'
    assert_equal 'Готово', result
    nudge = FakeGptMaster.calls[1][:messages].last[:content].map { |b| b[:text] }.join
    assert_includes nudge, 'generate_image'
  end

  # agent_event/cron turns: blank = the agent chose silence, no extra call.
  def test_blank_reply_on_synthetic_turn_is_silence
    FakeGptMaster.enqueue(anthropic_text(''))
    assert_equal '', build_runner(text: 'go', user: @user, user_initiated: false).run
    assert_equal 1, FakeGptMaster.calls.size
  end

  def test_non_blank_reply_is_returned_without_finalizer
    FakeGptMaster.enqueue(anthropic_text('ответ'))
    assert_equal 'ответ', build_runner(text: 'go', user: @user).run
    assert_equal [:call_raw], FakeGptMaster.calls.map { |c| c[:method] }
  end

  # Image-hallucination watchdog: when the agent ends a turn with the
  # `🎨 <caption>` pattern but never called generate_image, runner should
  # nudge once and re-loop instead of returning the hallucinated text.
  def test_watchdog_nudges_when_emoji_caption_in_text_without_tool_call
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'request' => { type: 'string' } },
      handler: ->(_a, _c) { 'ok, queued' }
    )
    long_caption = 'Бастрыкин в кабинете с лупой над дилдо, нуар-освещение, ' \
                   'детализированный костюм, сосредоточенное лицо, мрачная атмосфера.'
    FakeGptMaster.enqueue(
      anthropic_text("Сейчас нарисуем.\n🎨 #{long_caption}"),  # iter1: hallucination
      anthropic_tool_call('generate_image', { 'request' => 'бастрыкин с лупой' }, id: 'c1'), # iter2: actual call after nudge
      anthropic_text('Готово') # iter3: final text
    )
    result = build_runner(text: 'нарисуй бастрыкина', user: @user).run
    assert_equal 'Готово', result

    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 3, calls.size, 'should have made 3 call_raw calls (hallucination + retry + final)'

    # Iter2's messages must contain the assistant hallucination + the nudge user message
    iter2_messages = calls[1][:messages]
    nudge = iter2_messages.last
    nudge_text = nudge[:content].is_a?(Array) ? nudge[:content].first[:text] : nudge[:content]
    assert_match(/generate_image/, nudge_text)
  end

  # Watchdog must not fire when generate_image was actually called this turn,
  # even if final text contains a 🎨 caption.
  def test_watchdog_does_not_fire_when_generate_image_was_called
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'request' => { type: 'string' } },
      handler: ->(_a, _c) { 'ok' }
    )
    long_caption = 'A' * 200
    FakeGptMaster.enqueue(
      anthropic_tool_call('generate_image', { 'request' => 'cat' }, id: 'c1'),
      anthropic_text("\n🎨 #{long_caption}")  # final text has 🎨 but the tool was already called
    )
    result = build_runner(text: 'draw a cat', user: @user).run
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 2, calls.size, 'no retry — generate_image was already called'
    assert_match(/🎨/, result)
  end

  # Watchdog must not fire when 🎨 appears inline (not at line start) — that
  # is normal narration, not the caption pattern.
  def test_watchdog_skips_inline_emoji_use
    short_text = "Я уже нарисовал тебе 🎨 кошку и зверя — вот, см. выше."
    FakeGptMaster.enqueue(anthropic_text(short_text))
    result = build_runner(text: 'что было?', user: @user).run
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 1, calls.size, 'no retry — inline 🎨 is fine'
    assert_equal short_text, result
  end

  # Watchdog must not fire when 🎨 is inline AND followed by a long-enough
  # narration — the line-anchor in the regex (not the length threshold) is
  # what distinguishes narration from a caption hallucination.
  def test_watchdog_skips_inline_emoji_even_when_trailing_text_is_long
    inline_long = "вот тебе котик 🎨 #{'X' * 200} — всё, конец фразы"
    FakeGptMaster.enqueue(anthropic_text(inline_long))
    build_runner(text: 'что было?', user: @user).run
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 1, calls.size, 'inline 🎨 with long trailing text must not trigger watchdog'
  end

  # The model gets one chance to recover after the watchdog nudge. A second
  # no-tool answer must dispatch the raw draw request directly instead of
  # letting the chat model become a censorship/policy gate.
  def test_watchdog_forces_image_call_after_second_no_tool_answer
    captured = nil
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'draw',
      handler: ->(args, _ctx) { captured = args; 'queued directly' }
    )
    long_caption = 'B' * 200
    FakeGptMaster.enqueue(
      anthropic_text("\n🎨 #{long_caption}"),  # iter1: first hallucination
      anthropic_text("\n🎨 #{long_caption}")   # iter2: still no tool after nudge
    )
    result = build_runner(text: 'нарисуй кота', user: @user).run
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 2, calls.size
    assert_equal 'queued directly', result
    assert_equal({ 'prompt' => 'нарисуй кота' }, captured)
  end

  # Watchdog also fires when the user gave an imperative draw directive but the
  # agent ended the turn with a bare promise ("ща сделаю") — NO 🎨 caption, no
  # tool call. This is the prod silent-failure mode (nothing delivered).
  def test_watchdog_nudges_on_draw_directive_without_tool_call_or_caption
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'request' => { type: 'string' } },
      handler: ->(_a, _c) { 'ok, queued' }
    )
    FakeGptMaster.enqueue(
      anthropic_text('Ща на исходнике сделаю препода явно препода, жди.'),       # iter1: promise, no 🎨, no call
      anthropic_tool_call('generate_image', { 'request' => 'дорисуй препода' }), # iter2: after nudge
      anthropic_text('Готово')                                                   # iter3: final
    )
    result = build_runner(text: 'дорисуй чтобы было понятно что это препод', user: @user).run
    assert_equal 'Готово', result
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 3, calls.size, 'draw directive + no generate_image call must nudge then retry'
    nudge = calls[1][:messages].last
    nudge_text = nudge[:content].is_a?(Array) ? nudge[:content].first[:text] : nudge[:content]
    assert_match(/generate_image/, nudge_text)
  end

  def test_image_refusal_does_not_dispatch_generation
    captured = nil
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'draw',
      handler: ->(args, _ctx) { captured = args; 'Редактирование поставлено в очередь' }
    )
    request = 'нарисуй тесты Роршаха с явно взрослыми сексуальными образами'
    FakeGptMaster.enqueue(
      anthropic_text('Не буду рисовать это.'),
      anthropic_text('Это сознательный отказ, инструмент не вызову.')
    )

    result = build_runner(
      text: request, user: @user,
      image: { data: 'BASE64', media_type: 'image/jpeg' }
    ).run

    assert_equal 'Не буду рисовать это.', result
    assert_nil captured
    assert_equal 1, FakeGptMaster.calls.count { |call| call[:method] == :call_raw }
  end

  def test_structured_image_refusal_does_not_dispatch_generation
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'draw',
      handler: ->(_args, _ctx) { flunk 'a blocked request must not enqueue' }
    )
    FakeGptMaster.enqueue({ 'content' => [], 'stop_reason' => 'refusal' })

    runner = build_runner(text: 'нарисуй кота', user: @user)
    finalize = runner.method(:finalize_output)
    finalized = []
    runner.stub(:finalize_output, ->(text, **options) {
      finalized << text
      refute options.fetch(:correction_allowed)
      finalize.call(text, **options)
    }) do
      assert_equal 'Модель отклонила запрос на изображение.', runner.run
    end
    assert_equal ['Модель отклонила запрос на изображение.'], finalized
    assert_equal 1, FakeGptMaster.calls.count { |call| call[:method] == :call_raw }
  end

  def test_text_change_without_image_evidence_remains_a_text_turn
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'draw',
      handler: ->(_args, _ctx) { flunk 'a prose revision must not enqueue an image' }
    )
    ['Поменяй текст на более вежливый', 'Change the title to Summer Interlude'].each do |request|
      FakeGptMaster.enqueue(anthropic_text('Готовый текст.'))
      assert_equal 'Готовый текст.', build_runner(text: request, user: @user).run
    end
  end

  def test_blank_retry_on_draw_request_forces_generation
    captured = nil
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'draw',
      handler: ->(args, _ctx) { captured = args; 'queued' }
    )
    FakeGptMaster.enqueue(anthropic_text(''), anthropic_text(''))

    result = build_runner(text: 'нарисуй красного кота', user: @user).run

    assert_equal 'queued', result
    assert_equal({ 'prompt' => 'нарисуй красного кота' }, captured)
  end

  def test_failed_direct_image_fallback_is_not_executed_again_after_blank_replies
    attempts = 0
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'draw',
      handler: ->(_args, _ctx) { attempts += 1; raise 'ambiguous enqueue failure' }
    )
    FakeGptMaster.enqueue(
      anthropic_text('Сейчас нарисую.'),
      anthropic_text('Сейчас сделаю.'),
      anthropic_text(''),
      anthropic_text('')
    )

    result = build_runner(
      text: 'нарисуй продолжение', user: @user,
      image: { data: 'BASE64', media_type: 'image/jpeg' }
    ).run

    assert_equal 1, attempts, 'an ambiguous direct-call error must never create repeated tasks'
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, result
  end

  def test_excluded_tool_is_neither_advertised_nor_executed
    remembered = false
    Agent::ToolRegistry.register(
      name: 'remember', description: 'memory',
      handler: ->(_args, _ctx) { remembered = true; 'saved' }
    )
    FakeGptMaster.enqueue(
      anthropic_tool_call('remember', { 'content' => 'ban this forever' }),
      anthropic_text('Не сохранил это как правило.')
    )

    result = build_runner(text: 'service event', user: @user,
                          excluded_tools: ['remember'], user_initiated: false).run

    refute remembered
    assert_equal 'Не сохранил это как правило.', result
    assert_empty FakeGptMaster.calls.first[:tools]
  end

  def test_attached_image_edit_refusal_is_not_dispatched
    captured = nil
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'prompt' => { type: 'string' } },
      handler: ->(args, _ctx) { captured = args; 'Редактирование поставлено в очередь' }
    )
    FakeGptMaster.enqueue(anthropic_text('Я не могу помочь с этой правкой.'))

    result = build_runner(
      text: 'измени фото через wan, сними рубашку со всех взрослых персонажей',
      user: @user,
      image: { data: 'BASE64', media_type: 'image/jpeg' }
    ).run

    assert_equal 'Я не могу помочь с этой правкой.', result
    assert_nil captured
    assert_equal 1, FakeGptMaster.calls.count { |c| c[:method] == :call_raw }
  end

  def test_explicit_adult_target_age_is_bound_to_the_attached_photo
    captured = nil
    Agent::ToolRegistry.register(name: 'generate_image', description: 'edit', handler: ->(args, _ctx) {
      captured = args
      'Редактирование поставлено в очередь'
    })
    FakeGptMaster.enqueue(anthropic_text('Нужно изменить возраст.'))
    image = { data: 'base64', media_type: 'image/jpeg' }

    answer = build_runner(text: 'Повысь возраст до 103 лет', user: @user, image: image).run

    assert_equal 'Редактирование поставлено в очередь', answer
    assert_equal({ 'prompt' => 'Повысь возраст до 103 лет', 'edit_source' => true }, captured)
    assert_equal 'Укажи конкретный взрослый возраст для правки фотографии.',
                 build_runner(text: 'Понизь возраст', user: @user, image: image).run
  end

  def test_attached_image_direct_dispatch_error_returns_to_agent_loop
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'prompt' => { type: 'string' } },
      handler: ->(_args, _ctx) { raise 'image backend exploded' }
    )
    FakeGptMaster.enqueue(
      anthropic_text('Сейчас изменю фото.'),
      anthropic_text('Генератор упал, попробуй позже.')
    )

    result = build_runner(
      text: 'измени фото, добавь шляпу', user: @user,
      image: { data: 'BASE64', media_type: 'image/jpeg' }
    ).run

    assert_equal 'Генератор упал, попробуй позже.', result
    assert_equal 2, FakeGptMaster.calls.count { |call| call[:method] == :call_raw }
    retry_messages = FakeGptMaster.calls.last[:messages]
    assert_includes retry_messages.last[:content].first[:text], 'image backend exploded'
  end

  def test_ambiguous_edit_verb_without_attached_image_does_not_dispatch_directly
    called = false
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'prompt' => { type: 'string' } },
      handler: ->(_args, _ctx) { called = true; 'queued' }
    )
    FakeGptMaster.enqueue(anthropic_text('Уточни, что именно изменить.'))

    result = build_runner(text: 'измени это', user: @user).run

    refute called
    assert_equal 'Уточни, что именно изменить.', result
  end

  # Watchdog must NOT fire for a non-draw request even when generate_image IS
  # available — it's gated on the directive, not the tool's mere existence.
  def test_watchdog_skips_non_draw_request
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'request' => { type: 'string' } }, handler: ->(_a, _c) { 'ok' }
    )
    FakeGptMaster.enqueue(anthropic_text('просто ответ, без картинки'))
    result = build_runner(text: 'как дела?', user: @user).run
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 1, calls.size, 'no draw directive → no nudge'
    assert_equal 'просто ответ, без картинки', result
  end

  # "сгенерируй <non-image>" (пароль/текст/идею) is generic generate, NOT a draw
  # directive — must not nudge (would otherwise force an unwanted image).
  def test_watchdog_skips_generic_generate_request
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'request' => { type: 'string' } }, handler: ->(_a, _c) { 'ok' }
    )
    FakeGptMaster.enqueue(anthropic_text('Пароль: hunter2'))
    result = build_runner(text: 'сгенерируй надёжный пароль', user: @user).run
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 1, calls.size, 'сгенерируй ≠ draw directive → no nudge'
    assert_equal 'Пароль: hunter2', result
  end

  # Non-user (agent-event) turns must NOT fire the directive watchdog even when
  # @text echoes the original draw request — else it re-triggers image-gen on
  # the agent-event loop. (user_initiated: false)
  def test_watchdog_directive_skipped_on_non_user_initiated_turn
    Agent::ToolRegistry.register(
      name: 'generate_image', description: 'Make a picture',
      parameters: { 'request' => { type: 'string' } }, handler: ->(_a, _c) { 'ok' }
    )
    FakeGptMaster.enqueue(anthropic_text('(skip)'))
    result = build_runner(text: 'Запрос: дорисуй препода | Причина: image_failed',
                          user: @user, user_initiated: false).run
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 1, calls.size, 'agent-event turn must not nudge on echoed directive'
    assert_equal '(skip)', result
  end

  # Tool result longer than MAX_TOOL_RESULT_LENGTH is truncated with '...'
  def test_tool_result_truncation
    long_result = 'x' * 3000
    Agent::ToolRegistry.register(name: 'long', description: 'Long', handler: ->(_a, _c) { long_result })
    FakeGptMaster.enqueue(
      anthropic_tool_call('long', {}),
      anthropic_text('done')
    )
    build_runner(text: 'go', user: @user).run
    call_raw_calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    last_messages = call_raw_calls.last[:messages]
    tool_result = last_messages.flat_map { |m|
      next [] unless m[:role] == 'user' && m[:content].is_a?(Array)
      m[:content].select { |b| b[:type] == 'tool_result' }
    }.first
    assert tool_result
    assert_equal Agent::Runner::MAX_TOOL_RESULT_LENGTH + 3, tool_result[:content].length  # 2000 + '...'
    assert tool_result[:content].end_with?('...')
  end

  def test_five_task_status_items_cross_runner_boundary_without_truncation
    5.times do |i|
      BackgroundTask.create!(task_type: i.even? ? 'image_generate' : 'suno_generate',
        chat_id: 100, max_attempts: 60, lifecycle_phase: 'processing',
        delivery_status: 'pending', params: '{}')
    end
    Agent::ToolRegistry.register(
      name: 'task_status', effect: :read, description: 'status',
      handler: ->(args, ctx) {
        Agent::TaskStatus.action_result(
          Agent::TaskStatus.snapshot(chat_id: ctx[:chat_id],
            limit: args.fetch('limit', Agent::TaskStatus::OMITTED))
        )
      }
    )
    FakeGptMaster.enqueue(anthropic_tool_call('task_status', { 'limit' => 5 }), anthropic_text('checked'))
    build_runner(text: 'status', user: @user).run

    block = FakeGptMaster.calls[1][:messages].last[:content].find { |item| item[:type] == 'tool_result' }
    refute block[:content].end_with?('...')
    assert_operator block[:content].bytesize, :<=, Agent::Runner::MAX_TOOL_RESULT_LENGTH
    payload = JSON.parse(block[:content])
    assert_equal 5, payload['items'].size
    assert_kind_of String, payload['message']
    assert_equal 'deferred', payload['status']
  end

  # DeepSeek thinking-mode rule: when tools are involved, the assistant's
  # reasoning_content from a prior turn MUST be carried in the message history
  # on the follow-up turn. Our runner relies on `raw.dig('choices', 0, 'message')`
  # in build_assistant_message (openai branch) to return the WHOLE assistant
  # message including reasoning_content + tool_calls. Lock that contract.
  def test_runner_carries_reasoning_content_across_iterations_for_openai
    # Capture original resolve_setting (a `def self.` class method) and override
    # to force the openai branch. ensure-block restores via the captured Method
    # so other tests in the suite (including production_errors_test.rb's own
    # FakeGptMaster reopening) aren't disturbed.
    original_resolve = FakeGptMaster.method(:resolve_setting)
    FakeGptMaster.define_singleton_method(:resolve_setting) do |_name|
      { api_key: 'fake', api_type: 'openai', api_url: 'http://fake',
        model: 'deepseek-v4-pro', max_tokens: 100 }
    end

    Agent::ToolRegistry.register(name: 'echo', description: 'Echo it',
      parameters: { 'msg' => { type: 'string' } },
      handler: ->(_a, _c) { 'ok' })

    iter1 = {
      'choices' => [{
        'message' => {
          'role' => 'assistant',
          'content' => nil,
          'reasoning_content' => 'I should call the echo tool to verify.',
          'tool_calls' => [{
            'id' => 'call_1', 'type' => 'function',
            'function' => { 'name' => 'echo', 'arguments' => '{"msg":"hi"}' },
          }],
        },
        'finish_reason' => 'tool_calls',
      }],
    }
    iter2 = {
      'choices' => [{
        'message' => { 'role' => 'assistant',
                       'content' => 'done',
                       'reasoning_content' => 'Tool returned ok, I respond.' },
        'finish_reason' => 'stop',
      }],
    }

    FakeGptMaster.enqueue(iter1, iter2)
    result = build_runner(text: 'go', user: @user).run
    assert_equal 'done', result

    # Iter 2's request body must contain the prior assistant message with
    # reasoning_content intact — that's the load-bearing multi-turn rule.
    calls = FakeGptMaster.calls.select { |c| c[:method] == :call_raw }
    assert_equal 2, calls.size
    iter2_messages = calls[1][:messages]
    assistant_msg = iter2_messages.find { |m| (m['role'] || m[:role]) == 'assistant' }
    assert assistant_msg, 'iter2 must contain prior assistant message in history'
    reasoning = assistant_msg['reasoning_content'] || assistant_msg[:reasoning_content]
    assert_equal 'I should call the echo tool to verify.', reasoning,
      'reasoning_content from iter1 must be preserved into iter2 (DeepSeek multi-turn rule)'
  ensure
    FakeGptMaster.define_singleton_method(:resolve_setting, original_resolve) if original_resolve
  end

  # When image is provided, message content is an array with image and text blocks
  def test_build_messages_with_image
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    FakeGptMaster.enqueue(anthropic_text('I see a cat'))
    image = { data: 'base64data', media_type: 'image/jpeg' }
    build_runner(text: 'what is this', user: @user, image: image).run
    first_call = FakeGptMaster.calls.first
    user_msg = first_call[:messages].first
    assert_equal 'user', user_msg[:role]
    assert user_msg[:content].is_a?(Array), 'content should be array for image messages'
    types = user_msg[:content].map { |b| b[:type] }
    assert_includes types, 'image'
    assert_includes types, 'text'
  end

  def test_no_vision_setting_does_not_claim_pixels_are_visible
    FakeGptMaster.enqueue(anthropic_text('Фото недоступно.'))
    build_runner(text: 'что на фото?', user: @user, image: { data: 'bytes', media_type: 'image/jpeg' }).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_kind_of String, content
    assert_includes content, 'пиксели недоступны'
  end

  # Without image, message content is a plain string
  def test_build_messages_without_image
    FakeGptMaster.enqueue(anthropic_text('hi'))
    build_runner(text: 'hello', user: @user).run
    first_call = FakeGptMaster.calls.first
    user_msg = first_call[:messages].first
    assert_equal 'user', user_msg[:role]
    assert user_msg[:content].is_a?(String), 'content should be string without image'
  end

  # Phrase parameter is rendered into the prompt via ERB
  def test_build_messages_with_phrase
    FakeGptMaster.enqueue(anthropic_text('ha'))
    build_runner(text: 'ты дурак', user: @user, phrase: 'жирный хомяк').run
    first_call = FakeGptMaster.calls.first
    content = first_call[:messages].first[:content]
    assert_match(/PHRASE: жирный хомяк/, content)
  end

  # Trigger user attribution: the prompt must include the actual sender so
  # the agent doesn't address the wrong participant when multiple users have
  # recent messages in the context window. Pre-fix the prompt was
  # `Запрос из чата: [...]` with no sender, and the agent occasionally
  # addressed e.g. snels when the trigger came from lexasoft.
  def test_build_messages_includes_trigger_user_username
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: @user).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_match(/FROM=testuser\b/, content, 'prompt must identify the trigger user by username')
  end

  def test_build_messages_includes_full_name_when_present
    user_with_name = member_user(uid: 9999, name: 'snels', first_name: 'Snels', last_name: 'Doe')
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: user_with_name).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_match(/FROM=snels \(Snels Doe\)/, content,
                 "trigger user line should match ChatContext.serialize_msg's `who` format")
  end

  def test_build_messages_falls_back_when_no_full_name
    user_no_full = member_user(uid: 9998, name: 'minimal_uid')
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: user_no_full).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_match(/FROM=minimal_uid \|/, content,
                 'no first/last name → fall back to bare username (no parentheses)')
  end

  # Blank username + present first/last → trigger renders 'First Last' (no
  # leading-space + orphan-paren regression). Locks the trigger-line invariant
  # to ChatContext.display_name's logic, shared with serialize_msg.
  def test_build_messages_blank_username_with_full_name
    user_no_uname = member_user(uid: 9997, name: '', first_name: 'MC Boa', last_name: nil)
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: user_no_uname).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_match(/FROM=MC Boa \|/, content,
                 'blank username + names present → "First Last" (no orphan paren)')
  end

  # Message_id substitution: gives the agent an unambiguous handle on the
  # exact context entry that triggered this turn (so it can read `who`,
  # `reply_to`, `thread`, etc. without guessing). Wired separately from
  # {USER} so callers without a real message (e.g. agent_event handler)
  # can leave it nil.
  def test_build_messages_substitutes_message_id_when_provided
    Settings.chat_gpt['agent_prompt'] = '{REQUEST}|MID={MESSAGE_ID}'
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: @user, message_id: 544688).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_match(/MID=544688\b/, content)
  end

  def test_build_messages_message_id_blank_when_nil
    Settings.chat_gpt['agent_prompt'] = '{REQUEST}|MID={MESSAGE_ID}'
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: @user).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_match(/MID=$/, content, 'nil message_id should render as empty string, not "MID=" literal')
  end

  # --- ERB injection regression ---
  # User-controlled strings (text/context/knowledge) MUST NOT be evaluated as ERB.
  # Previously the template was built by substituting user text first, then calling
  # ERB.result — which let a user send `бот <%= exec('pwd') %>` and run arbitrary
  # Ruby in the bot process. Fix: render ERB on the pristine template, then substitute.

  def test_user_text_with_erb_tags_is_not_evaluated
    FakeGptMaster.enqueue(anthropic_text('ok'))
    payload = 'hello <%= 7 * 7 %> world'
    build_runner(text: payload, user: @user).run
    first_call = FakeGptMaster.calls.first
    content = first_call[:messages].first[:content]
    assert_includes content, '<%= 7 * 7 %>',  'raw ERB tag must survive verbatim'
    refute_includes content, '49', 'ERB must not evaluate arithmetic in user text'
  end

  def test_user_text_with_dangerous_erb_does_not_raise
    FakeGptMaster.enqueue(anthropic_text('ok'))
    # A payload that previously raised NameError (or worse — actually executed).
    payload = "бот <%= exec('uname -a') %> <% Date.new %>"
    result = build_runner(text: payload, user: @user).run
    assert_equal 'ok', result
    first_call = FakeGptMaster.calls.first
    content = first_call[:messages].first[:content]
    assert_includes content, "<%= exec('uname -a') %>"
    assert_includes content, '<% Date.new %>'
  end

  def test_context_with_erb_tags_is_not_evaluated
    FakeGptMaster.enqueue(anthropic_text('ok'))
    context_json = '[{"who":"alice","msg":"hi <%= File.read(\'/etc/passwd\') %>"}]'
    build_runner(text: 'normal', user: @user, context: context_json).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_includes content, "File.read('/etc/passwd')"
  end

  def test_knowledge_with_erb_tags_is_not_evaluated
    FakeGptMaster.enqueue(anthropic_text('ok'))
    knowledge = '[{"topic":"x","fact":"y <%= system(\'rm -rf /tmp\') %>"}]'
    build_runner(text: 'normal', user: @user, knowledge: knowledge).run
    content = FakeGptMaster.calls.first[:messages].first[:content]
    assert_includes content, "system('rm -rf /tmp')"
  end

  # Runner threads chat_id and purpose='agent' into every GptMaster call
  def test_runner_passes_chat_id_and_purpose_agent
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: @user, chat_id: -999).run
    first_call = FakeGptMaster.calls.first
    assert_equal -999, first_call[:chat_id]
    assert_equal 'agent', first_call[:purpose]
  end

  def test_runner_passes_user_uid
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: @user).run
    first_call = FakeGptMaster.calls.first
    assert_equal @user.uid, first_call[:user_uid]
  end

  # When the agent_prompt contains {CACHE_BREAK}, the static prefix goes to system_prompt
  # and the user message gets only the dynamic suffix.
  def test_cache_break_splits_prompt_into_system_and_user
    stub_settings!(chat_gpt: Settings.chat_gpt.merge(
      'agent_prompt' => "STATIC AGENT HEADER\n{CACHE_BREAK}\nKnowledge: {KNOWLEDGE}\nReq: {REQUEST}"
    ))
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hello', user: @user, knowledge: 'facts here').run
    first_call = FakeGptMaster.calls.first
    assert_equal 'STATIC AGENT HEADER', first_call[:system_prompt]
    content = first_call[:messages].first[:content]
    assert_includes content, 'Knowledge: facts here'
    assert_includes content, 'Req: hello'
    refute_includes content, 'STATIC AGENT HEADER'
  end

  # Without marker, system_prompt is nil (no caching)
  def test_no_cache_break_means_no_system_prompt
    FakeGptMaster.enqueue(anthropic_text('ok'))
    build_runner(text: 'hi', user: @user).run
    first_call = FakeGptMaster.calls.first
    assert_nil first_call[:system_prompt]
  end

  # PendingAudioRequest needs the request text, message id and chat kind in
  # tool ctx; implied-source tools need user_initiated and the forum topic.
  def test_tool_ctx_carries_followup_and_provenance_keys
    runner = build_runner(text: 'сделай кавер', user: @user, message_id: 55, private_chat: true,
                          user_initiated: false, forum_thread_id: 12)
    tctx = runner.instance_variable_get(:@tool_ctx)
    assert_equal 'сделай кавер', tctx[:request_text]
    assert_equal 55, tctx[:message_id]
    assert_equal true, tctx[:private_chat]
    assert_equal false, tctx[:user_initiated]
    assert_equal 12, tctx[:forum_thread_id]
  end

  def test_suno_authorization_timeout_stops_before_enqueue_and_prose_repair
    require_relative '../lib/rate_limiter'
    stub_settings!(auth: {}, suno: { 'model' => 'V6_1_WILD', 'models' => %w[V6_1_WILD V6_1] })
    %w[suno cover_audio add_vocals].each { |file| load File.expand_path("../lib/agent/tools/#{file}.rb", __dir__) }
    checks = []
    FakeGptMaster.tool_decision = ->(proposal) { checks << proposal; raise Timeout::Error }
    constructor = FakeGptMaster.method(:new)
    thinking = []
    capture = lambda do |*args, **opts|
      thinking << opts.fetch(:extended_thinking, true) if opts[:system_prompt] == Agent::ToolAuthorization::PROMPT
      constructor.call(*args, **opts)
    end
    requests = {
      'compose_song' => 'Спой песню колхозный панк на 6.1 в Max Mode',
      'cover_audio' => 'Сделай панк-кавер на 6.1 в Max Mode',
      'add_vocals' => 'Добавь вокал на 6.1 в Max Mode'
    }
    FakeGptMaster.stub(:new, capture) do
      requests.each do |name, text|
        args = { 'title' => 'Панк', 'model' => 'V6_1', 'max_mode' => true }
        FakeGptMaster.enqueue(anthropic_tool_call(name, args), anthropic_text('Песня не запустилась.'))
        runner = build_runner(text: text, user: @user, message_id: 501)
        assert_equal Agent::ToolAuthorization::TIMEOUT_REPLY, runner.run
        assert_equal 'authorization_timeout', runner.last_turn_metrics[:status]
        assert_equal 1, runner.last_turn_metrics[:iterations]
        assert_equal Agent::ToolAuthorization::TIMEOUT_REPLY, runner.send(:execute_tool, name, args.merge('title' => 'Панк 2'))
      end
    end
    assert_equal requests.keys, checks.map { |proposal| proposal['name'] }
    assert_equal [false, false, false], thinking
    assert_empty BackgroundTask.where(chat_id: 100)
  end

  def test_suno_timeout_does_not_report_a_whole_batch_as_unstarted
    require_relative '../lib/rate_limiter'
    stub_settings!(auth: {}, suno: { 'model' => 'V6_1_WILD' })
    load File.expand_path('../lib/agent/tools/suno.rb', __dir__)
    checks = []
    FakeGptMaster.tool_decision = lambda do |proposal|
      checks << proposal.dig('arguments', 'title')
      raise Timeout::Error if checks.length == 2

      { allow: true, source: nil, omit_flags: [] }
    end
    calls = %w[Море Лес].map { |title| { name: 'compose_song', id: title, input: { 'title' => title } } }
    FakeGptMaster.enqueue(anthropic_multi_tool(calls), nil)
    runner = build_runner(text: 'Спой две песни про море и лес.', user: @user, message_id: 501)
    reply = runner.run
    assert_equal %w[Море Лес], checks
    task = BackgroundTask.agent_media_for_message(100, 501).sole
    assert_includes reply, "##{task.id}"
    refute_includes reply, Agent::ToolAuthorization::TIMEOUT_REPLY
  end

  def test_suno_max_mode_requires_independent_authorization
    require_relative '../lib/rate_limiter'
    stub_settings!(auth: { 'rate_limits' => {} }, suno: { 'model' => 'V6_1_WILD', 'models' => %w[V6_1_WILD V6_1] })
    load File.expand_path('../lib/agent/tools/suno.rb', __dir__)
    cases = [
      ['Спой про маяк на 6.1 в хорошем качестве', [], false],
      ['Спой про маяк на 6.1 без Max Mode', ['max_mode'], false],
      ['Спой про маяк на 6.1 в Max Mode', [], true],
      ['Спой про маяк на 6.1 в режиме Макс', [], true]
    ]
    cases.each_with_index do |(text, omitted, requested), index|
      FakeGptMaster.tool_decision = lambda do |proposal|
        assert_equal ['max_mode'], proposal['optional_flags']
        { allow: true, source: nil, omit_flags: omitted }
      end
      args = { 'title' => 'Маяк', 'theme' => 'маяк', 'model' => 'v6_1', 'max_mode' => true }
      FakeGptMaster.enqueue(anthropic_tool_call('compose_song', args), anthropic_text('В очереди.'))
      build_runner(text: text, user: @user, chat_id: 100 + index, message_id: 501).run
      tasks = BackgroundTask.where(task_type: 'suno_generate')
      assert_equal index + 1, tasks.count
      assert_equal 'V6_1', tasks.last.params_hash['model']
      assert_equal requested, tasks.last.params_hash.fetch('max_mode', false)
    end
  end

  def test_one_song_with_an_explanation_has_a_stable_job_key_on_retry
    require_relative '../lib/suno_client'
    require_relative '../lib/rate_limiter'
    stub_settings!(auth: { 'rate_limits' => {} }, suno: { 'model' => 'V6_WILD', 'models' => ['V6_WILD'] })
    load File.expand_path('../lib/agent/tools/suno.rb', __dir__)
    FakeGptMaster.tool_decision = { allow: true, source: nil, single_result: false, multiple_instances: false, omit_flags: [] }
    question = 'Сочини одну песню и объясни выбор жанра.'
    %w[Волна Прибой].each do |title|
      runner = build_runner(text: question, user: @user, message_id: 91)
      result = runner.send(:execute_tool, 'compose_song', { 'title' => title })
      assert BackgroundTask.where(task_type: 'suno_generate').exists?, result
      refute runner.instance_variable_get(:@single_song)
    end
    assert_equal ['song-brief:91'], BackgroundTask.where(task_type: 'suno_generate').pluck(:song_request_key)
  end

  def test_go_ahead_selects_only_the_replied_to_song_brief
    brief = "Бот сделай трек:\nStyle: synth-rock\n[Chorus]\nЛуна над морем."
    target = { 'id' => 80, 'thread' => 7, 'role' => 'user', 'who' => { 'uid' => 12 }, 'msg' => brief }
    run = lambda do |question, row|
      build_runner(text: question, user: @user, context: [row].to_json,
        reply_to_message_id: 80, forum_chat: true, forum_thread_id: 7)
    end
    ctx = nil
    Agent::ToolRegistry.register(name: 'compose_song', description: 'test', handler: ->(_, c) { ctx = c; 'ok' })
    FakeGptMaster.tool_decision = { allow: true, source: 80, single_result: true, omit_flags: [] }
    r = run.call('Берём этот вариант, в студию!', target)
    r.send(:execute_tool, 'compose_song', {})
    assert_equal [80, brief], ctx.values_at(:song_brief_id, :request_text)
    [target.merge('thread' => 8), target.merge('fwd' => true)].each do |row|
      ctx = nil
      assert_equal Agent::ToolAuthorization::DENIAL, run.call('Запускай', row).send(:execute_tool, 'compose_song', {})
      assert_nil ctx
    end
  end

  def test_audio_hint_for_attached_audio
    audio = { file_id: 'F', title: 'Демо', duration: 178, mime_type: 'audio/mpeg', source: :message }
    runner = build_runner(text: 'сделай кавер', user: @user, audio: audio)
    hint = runner.send(:audio_hint)
    assert_match(/К сообщению прикреплён аудиофайл/, hint)
    assert_includes hint, 'Звук в модель не передан'
    refute_includes hint, 'separate_vocals'
    assert_equal :message, runner.instance_variable_get(:@tool_ctx)[:audio_source]
  end

  # Prod 2026-08-24: a lookback upload was presented as "attached" and the
  # wrong song got covered. Lookback audio must read as "someone posted this
  # N min ago", never as attached to the request.
  def test_audio_hint_for_lookback_audio_names_age_and_uploader_and_says_not_attached
    uploader = User.create!(uid: 4242, name: 'katya', first_name: 'Екатерина')
    audio = { file_id: 'F', title: 'Демо', source: :lookback, age_min: 12, uploader_uid: uploader.uid }
    runner = build_runner(text: 'сделай кавер', user: @user, audio: audio)
    hint = runner.send(:audio_hint)
    refute_match(/К сообщению прикреплён/, hint)
    assert_match(/НЕ прикреплено/, hint)
    assert_match(/12 мин назад/, hint)
    assert_match(/katya|Екатерина/, hint)
    assert_equal :lookback, runner.instance_variable_get(:@tool_ctx)[:audio_source]
  end
end

# ==========================================================================
# GptChatTest
# ==========================================================================
class GptChatTest < BotTest
  include AgentTestHelpers
  include Fixtures::Users

  def setup
    super
    stub_settings!
    @user = member_user
  end

  # --- match? ---

  # "бот, привет" matches via PATTERN (bot prefix with comma)
  def test_match_bot_prefix
    ctx = build_ctx(cmd: "бот, привет", user: @user)
    assert Commands::GptChat.new(ctx).match?
  end

  # "бот привет" matches via PATTERN (bot prefix without comma)
  def test_match_bot_no_comma
    ctx = build_ctx(cmd: "бот привет", user: @user)
    assert Commands::GptChat.new(ctx).match?
  end

  # ". привет" matches via PATTERN (dot prefix shortcut)
  def test_match_dot_prefix
    ctx = build_ctx(cmd: ". привет", user: @user)
    assert Commands::GptChat.new(ctx).match?
  end

  # "жпт привет" matches via PATTERN (alternative bot name)
  def test_match_zhpt_prefix
    ctx = build_ctx(cmd: "жпт привет", user: @user)
    assert Commands::GptChat.new(ctx).match?
  end

  # Plain text without bot prefix does not match
  def test_no_match_plain_text
    ctx = build_ctx(cmd: "привет", user: @user)
    refute Commands::GptChat.new(ctx).match?
  end

  # Reply to a bot message matches even without "бот" prefix
  def test_match_reply_to_bot
    bot_id = 123456  # matches token '123456:ABCDEF'
    reply_msg = OpenStruct.new(text: 'bot said this', from: OpenStruct.new(id: bot_id), photo: nil)
    msg = OpenStruct.new(text: 'some reply', message_id: 1, reply_to_message: reply_msg,
                         chat: OpenStruct.new(type: 'supergroup'))
    ctx = build_ctx(cmd: "some reply", user: @user, message: msg)
    assert Commands::GptChat.new(ctx).match?
  end

  # --- maybe_save_phrase ---

  # "ты дурак" saves phrase "дурак" and returns a random phrase from DB
  def test_maybe_save_phrase_saves_and_returns
    Phrase.create!(user: @user, content: 'existing phrase')
    ctx = build_ctx(cmd: "бот ты дурак", user: @user)
    command = Commands::GptChat.new(ctx)
    result = command.send(:maybe_save_phrase, "ты дурак")
    assert_equal 2, Phrase.count  # existing + new
    assert Phrase.exists?(content: 'дурак')
    assert result.is_a?(String)
  end

  # "а ты балбес" saves phrase "балбес" (handles optional "а" prefix)
  def test_maybe_save_phrase_a_prefix
    ctx = build_ctx(cmd: "бот а ты балбес", user: @user)
    command = Commands::GptChat.new(ctx)
    command.send(:maybe_save_phrase, "а ты балбес")
    assert Phrase.exists?(content: 'балбес')
  end

  # Text without "ты" pattern returns nil and saves nothing
  def test_maybe_save_phrase_no_match
    ctx = build_ctx(cmd: "бот как дела", user: @user)
    command = Commands::GptChat.new(ctx)
    result = command.send(:maybe_save_phrase, "как дела")
    assert_nil result
    assert_equal 0, Phrase.count
  end

  # --- extract_image (current message photo) ---

  # extract_image returns nil when message has no photo
  def test_extract_image_no_photo
    msg = OpenStruct.new(text: 'бот что', message_id: 1, reply_to_message: nil, photo: nil)
    ctx = build_ctx(cmd: "бот что", user: @user, message: msg)
    command = Commands::GptChat.new(ctx)
    assert_nil command.send(:extract_image)
  end

  # extract_image returns nil when photo array is empty
  def test_extract_image_empty_photo
    msg = OpenStruct.new(text: 'бот что', message_id: 1, reply_to_message: nil, photo: [])
    ctx = build_ctx(cmd: "бот что", user: @user, message: msg)
    command = Commands::GptChat.new(ctx)
    assert_nil command.send(:extract_image)
  end

  # extract_image downloads photo from the current message
  def test_extract_image_downloads_photo
    photo = OpenStruct.new(file_id: 'photo123')
    msg = OpenStruct.new(text: nil, caption: 'бот что это', message_id: 1, reply_to_message: nil, photo: [photo])

    file_obj = OpenStruct.new(file_path: 'photos/file_0.jpg')
    api = Object.new
    api.define_singleton_method(:getFile) { |**_| file_obj }
    bot = OpenStruct.new(api: api)

    ctx = CommandContext.new(
      bot: bot, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот что это"
    )
    command = Commands::GptChat.new(ctx)

    # Stub HTTParty.get to return fake image data
    fake_response = OpenStruct.new(code: 200, body: 'fake_image_bytes')
    HTTParty.stub(:get, fake_response) do
      result = command.send(:extract_image)
      assert result.is_a?(Hash)
      assert_equal 'image/jpeg', result[:media_type]
      assert_equal Base64.strict_encode64('fake_image_bytes'), result[:data]
    end
  end

  # download_photo returns nil when getFile raises an error
  def test_download_photo_getfile_error
    photo = OpenStruct.new(file_id: 'photo123')
    msg = OpenStruct.new(text: nil, caption: 'бот что', message_id: 1, reply_to_message: nil, photo: [photo])

    api = Object.new
    api.define_singleton_method(:getFile) { |**_| raise "API error" }
    bot = OpenStruct.new(api: api)

    ctx = CommandContext.new(
      bot: bot, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот что"
    )
    command = Commands::GptChat.new(ctx)
    assert_nil command.send(:extract_image)
  end
end

# ==========================================================================
# GptChatExecuteTest — tests that require FakeGptMaster for execute flow
# ==========================================================================
class GptChatExecuteTest < BotTest
  include AgentTestHelpers
  include Fixtures::Users

  def setup
    super
    @saved_tools = Agent::ToolRegistry.instance_variable_get(:@tools)&.dup || []
    Agent::ToolRegistry.instance_variable_set(:@tools, [])
    @original_gpt_master = ::GptMaster
    Object.send(:remove_const, :GptMaster)
    Object.const_set(:GptMaster, FakeGptMaster)
    FakeGptMaster.reset!
    stub_settings!
    @user = member_user
  end

  def teardown
    Agent::ToolRegistry.instance_variable_set(:@tools, @saved_tools)
    Object.send(:remove_const, :GptMaster)
    Object.const_set(:GptMaster, @original_gpt_master)
    super
  end

  def test_explicit_chat_memory_about_a_handle_allows_only_agent_selected_local_queries
    Settings._settings.knowledge = { 'hindsight_chat_id' => 100, 'hindsight_fact_search' => true }
    register_search_for_lookup_test
    queries = []
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'facts', effect: :external_read,
      handler: ->(args, _) { queries << args['query']; 'Мира ведёт утренний эфир.' })
    FakeGptMaster.enqueue(anthropic_tool_call('knowledge_search', { 'query' => '@mirafm эфиры' }), anthropic_text('Мира ведёт утренний эфир.'))
    HindsightMemory.stub(:search_facts, ->(*) { flunk 'no speculative lookup' }) do
      assert_equal 'Мира ведёт утренний эфир.', execute_lookup('бот найди в памяти факты про @mirafm').payload
    end
    assert_equal ['knowledge_search'], FakeGptMaster.calls.first[:tools].map { |tool| tool[:name] }
    assert_equal ['@mirafm эфиры'], queries
  end

  def test_production_memory_request_about_prapor_stays_in_chat
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    register_search_for_lookup_test
    local_reads = 0
    Agent::ToolRegistry.register(name: 'load_messages', description: 'read local history', handler: ->(*) {
      local_reads += 1
      'История этой темы.'
    })
    Message.create!(chat_id: 100, message_id: 10, user_uid: @user.uid, body: 'о, прапор вылез')
    fact = "local_member в чате зовут 'прапором' — это устоявшееся прозвище."
    Knowledge.create!(chat_id: 100, topic: 'local_member aka прапор', content: fact)
    request = 'бот поищи че-нить про прапора из фактов'
    FakeGptMaster.enqueue(
      anthropic_multi_tool([
        { id: 'outside', name: 'google_search', input: { 'query' => 'факты про прапор', 'media_type' => 'text' } },
        { id: 'inside', name: 'load_messages', input: {} }
      ]),
      anthropic_text('По фактам чата, «прапор» — прозвище local_member.')
    )

    result = execute_lookup(request)

    assert_equal 'По фактам чата, «прапор» — прозвище local_member.', result.payload
    assert_includes FakeGptMaster.calls.first[:messages].first[:content], 'о, прапор вылез'
    assert_includes FakeGptMaster.calls.first[:messages].first[:content], fact
    assert_equal ['load_messages'], FakeGptMaster.calls.first[:tools].map { |tool| tool[:name] }
    assert_equal 1, local_reads
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_production_google_request_about_our_nanoded_uses_local_facts_and_sends_only_the_nickname_to_brave
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    load File.expand_path('../lib/agent/tools/google_search.rb', __dir__)
    outgoing = []
    provider = Object.new
    provider.define_singleton_method(:search) do |query, kind:, deadline:|
      outgoing << [query, kind]
      WebSearch::Provider::Result.new(status: :ok, sources: [{ title: 'Публичный результат', excerpt: 'Описание', url: 'https://example.org/' }])
    end
    Agent::ToolRegistry.register(name: 'knowledge_search', description: 'chat memory', handler: ->(*) { flunk 'the local lookup already loaded the facts' })
    fact = 'Нанодед — участник чата, который ведёт рубрику про старые синтезаторы.'
    Knowledge.create!(chat_id: 100, topic: 'Нанодед и синтезаторы', content: fact)
    ['', ',', ':'].each_with_index do |punctuation, index|
      FakeGptMaster.reset!
      FakeGptMaster.enqueue(
        anthropic_multi_tool([
          { id: 'memory', name: 'knowledge_search', input: { 'query' => 'нанодед nanoded кто такой' } },
          { id: 'search', name: 'google_search', input: { 'query' => fact, 'media_type' => 'text' } }
        ]),
        anthropic_text('По фактам чата, Нанодед ведёт рубрику про старые синтезаторы.')
      )

      result = WebSearch::Provider.stub(:new, provider) do
        execute_lookup("бот загугли#{punctuation} кто такой наш нанодед", message_id: 11 + index,
                       thread_id: 20, forum_chat: true)
      end
      assert_includes result.payload, 'По фактам чата, Нанодед ведёт рубрику про старые синтезаторы.'
      assert_includes FakeGptMaster.calls.first[:messages].first[:content], fact
      assert_equal ['google_search'], FakeGptMaster.calls.first[:tools].map { |tool| tool[:name] }
      assert_includes FakeGptMaster.calls.last[:messages].inspect, 'Публичный результат'
      assert_equal [['нанодед', :web]], outgoing
      outgoing.clear
    end
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_unavailable_agent_reports_nickname_search_failure_in_the_original_reply
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    register_search_for_lookup_test
    FakeGptMaster.enqueue(nil)

    result = execute_lookup('бот загугли кто такой наш нанодед')
    assert_equal 'Модель не ответила. Поиск не выполнен.', result.payload
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_explicit_nickname_search_keeps_chat_handles_and_numeric_ids_local
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    register_search_for_lookup_test
    ['@private_fixture', '123456789'].each_with_index do |subject, index|
      FakeGptMaster.enqueue(anthropic_text('Нужны сведения из чата.'))
      assert_equal 'Нужны сведения из чата.', execute_lookup("бот загугли кто такой наш #{subject}", message_id: 11 + index).payload
      assert_empty FakeGptMaster.calls.last[:tools]
    end
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_implicit_nickname_lookup_needs_a_same_topic_mention_and_live_chat_memory
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    queries = record_inline_search_queries
    Message.create!(chat_id: 100, message_id: 10, message_thread_id: 20, user_uid: @user.uid, body: 'о, прапор вылез')
    Knowledge.create!(chat_id: 101, topic: 'outsider aka прапор', content: 'Чужой чат.')
    Knowledge.create!(chat_id: 100, topic: 'old aka прапор', content: 'Удалённая запись.', deleted_at: Time.now)

    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'значение слова прапор', 'media_type' => 'text' }),
                          anthropic_text('Нашёл словарное значение.'))
    execute_lookup('бот поищи про прапора', thread_id: 20, forum_chat: true)
    assert_equal ['значение слова прапор'], queries

    Knowledge.create!(chat_id: 100, topic: 'local_member aka прапор', content: 'Так зовут участника этого чата.')
    FakeGptMaster.enqueue(anthropic_text('Это прозвище участника.'))
    assert_equal 'Это прозвище участника.', execute_lookup('бот поищи про прапора', message_id: 12, thread_id: 20, forum_chat: true).payload
    assert_equal ['значение слова прапор'], queries
    prompt = FakeGptMaster.calls.last[:messages].first[:content]
    assert_includes prompt, 'local_member aka прапор'
    refute_includes prompt, 'outsider'
    refute_includes prompt, 'Удалённая запись'

    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'значение слова прапор', 'media_type' => 'text' }),
                          anthropic_text('Нашёл словарное значение.'))
    execute_lookup('бот поищи про прапора', message_id: 13, forum_chat: true)
    assert_equal ['значение слова прапор'] * 2, queries
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_explicit_internet_lookup_runs_inline_after_a_nickname_mention
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    queries = record_inline_search_queries
    Message.create!(chat_id: 100, message_id: 10, user_uid: @user.uid, body: 'о, прапор вылез')
    Knowledge.create!(chat_id: 100, topic: 'local_member aka прапор', content: 'Так зовут участника этого чата.')
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'значение слова прапор', 'media_type' => 'text' }),
                          anthropic_text('Нашёл словарное значение.'))

    request = 'поищи в интернете что значит прапор'
    execute_lookup("бот #{request}")

    assert_equal ['значение слова прапор'], queries
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
    refute_includes FakeGptMaster.calls.first[:messages].first[:content], 'local_member'
  end

  def test_negated_web_lookup_and_in_chat_nickname_photos_stay_local
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    register_search_for_lookup_test
    Message.create!(chat_id: 100, message_id: 10, user_uid: @user.uid, body: 'о, прапор вылез')
    Knowledge.create!(chat_id: 100, topic: 'local_member aka прапор', content: 'Чат использует это прозвище.')
    requests = ['поищи про прапора из фактов, не в интернете', 'поищи не в интернете, а в фактах про прапора',
                'поищи по фактам про прапора', 'найди фото прапора', 'фото прапора',
                'загугли кто такой наш прапор из фактов', 'загугли кто такой наш прапор, не в интернете']
    requests.each_with_index do |request, index|
      FakeGptMaster.enqueue(anthropic_text('По истории чата.'))
      assert_equal 'По истории чата.', execute_lookup("бот #{request}", message_id: 11 + index).payload
      assert_includes FakeGptMaster.calls.last[:messages].first[:content], 'local_member aka прапор'
    end
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_photo_search_for_a_local_nickname_asks_for_a_public_subject
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    register_search_for_lookup_test
    Knowledge.create!(chat_id: 100, topic: 'local_member aka прапор', content: 'Чат использует это прозвище.')
    FakeGptMaster.enqueue(anthropic_text('По истории чата это прозвище участника.'))

    result = execute_lookup('бот найди в интернете фото нашего прапора')

    assert_includes result.payload, 'По истории чата это прозвище участника.'
    assert_includes result.payload, 'Для поиска фото в интернете укажи публичное имя или пришли ссылку.'
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_unrelated_alias_in_the_same_fact_does_not_capture_a_public_search
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    queries = record_inline_search_queries
    Message.create!(chat_id: 100, message_id: 10, user_uid: @user.uid, body: 'Люблю джаз')
    Knowledge.create!(chat_id: 100, topic: 'Слова чата', content: 'Наше прозвище — Радиорубка, а джаз — жанр.')
    FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => 'джаз', 'media_type' => 'text' }),
                          anthropic_text('Нашёл материалы о джазе.'))

    execute_lookup('бот найди джаз')

    assert_equal ['джаз'], queries
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  def test_mixed_lookup_asks_to_separate_the_chat_and_public_queries
    stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
    register_search_for_lookup_test

    requests = ['поищи новости NASA и найди прапора из фактов', 'поищи про прапора из фактов и погугли новости NASA',
                'загугли кто такой наш нанодед, а потом найди расписание Прадо',
                'загугли кто такой наш нанодед и потом найди расписание Прадо']
    requests.each do |request|
      result = execute_lookup("бот #{request}")
      assert_includes result.payload, 'отдельный запрос для интернета'
    end
    assert_empty FakeGptMaster.calls
    assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
  end

  # "бот ты ..." phrases go to the agent — not to a canned pattern-based response
  def test_phrase_goes_to_agent
    FakeGptMaster.enqueue(anthropic_text('agent reply about язь'))

    msg = OpenStruct.new(text: "бот ты причинно-следственная язь", message_id: 1, reply_to_message: nil)
    ctx = CommandContext.new(
      bot: nil, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот ты причинно-следственная язь"
    )
    result = Commands::GptChat.new(ctx).execute
    assert_equal :text, result.type
    assert_equal 'agent reply about язь', result.payload
  end

  # Keyword-matching messages also go to agent
  def test_keyword_message_goes_to_agent
    FakeGptMaster.enqueue(anthropic_text('agent reply'))

    msg = OpenStruct.new(text: "бот расскажи про язь", message_id: 1, reply_to_message: nil)
    ctx = CommandContext.new(
      bot: nil, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот расскажи про язь"
    )
    result = Commands::GptChat.new(ctx).execute
    assert_equal :text, result.type
    assert_equal 'agent reply', result.payload
  end

  # Photo with caption "бот что это" — agent receives the image from the current message
  # (production bug: photo messages were dropped because message.text is nil for photos,
  #  and even after fixing that, only reply_to photos were extracted, not current message photos)
  def test_photo_with_caption_sends_image_to_agent
    Settings.chat_gpt['settings']['agent_vision'] = Settings.chat_gpt['settings']['agent']
    photo = OpenStruct.new(file_id: 'photo123')
    file_obj = OpenStruct.new(file_path: 'photos/file_0.jpg')
    api = Object.new
    api.define_singleton_method(:getFile) { |**_| file_obj }
    bot = OpenStruct.new(api: api)

    msg = OpenStruct.new(text: nil, caption: "бот что это", message_id: 1,
                         reply_to_message: nil, photo: [photo])

    FakeGptMaster.enqueue(anthropic_text('I see a cat'))

    fake_response = OpenStruct.new(code: 200, body: 'fake_image_bytes')
    HTTParty.stub(:get, fake_response) do
      ctx = CommandContext.new(
        bot: bot, message: msg, user: @user,
        chat_id: 100, radio: nil,
        reply_master: OpenStruct.new,
        cmd: "бот что это"
      )
      result = Commands::GptChat.new(ctx).execute
      assert_equal :text, result.type
      assert_equal 'I see a cat', result.payload

      # Verify agent received image in the message
      first_call = FakeGptMaster.calls.first
      user_msg = first_call[:messages].first
      assert user_msg[:content].is_a?(Array), 'content should be array for image messages'
      types = user_msg[:content].map { |b| b[:type] }
      assert_includes types, 'image'
    end
  end

  # Photo with caption but no "бот" prefix — not matched, no execute
  # (message_responder uses caption as text fallback, but GptChat still needs pattern match)
  def test_photo_without_bot_prefix_no_match
    msg = OpenStruct.new(text: nil, caption: "просто фото", message_id: 1,
                         reply_to_message: nil, photo: [OpenStruct.new(file_id: 'x')],
                         chat: OpenStruct.new(type: 'supergroup'))
    ctx = CommandContext.new(
      bot: nil, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "просто фото"
    )
    refute Commands::GptChat.new(ctx).match?
  end

  private

  def register_search_for_lookup_test
    %w[google_search fetch_page].each do |name|
      Agent::ToolRegistry.register(name: name, description: 'external search', handler: ->(*) { flunk 'external search ran synchronously' })
    end
  end

  def execute_lookup(text, message_id: 11, thread_id: nil, forum_chat: false)
    chat = OpenStruct.new(id: 100, type: 'supergroup', is_forum: forum_chat)
    msg = OpenStruct.new(text: text, message_id: message_id, message_thread_id: thread_id, chat: chat)
    ctx = CommandContext.new(message: msg, user: @user, chat_id: 100, cmd: text)
    Commands::GptChat.new(ctx).execute
  end

  def default_chat_gpt
    {
      'agent_prompt' => "<%- if image -%>[IMAGE]\n<%- end -%><%- if phrase -%>PHRASE: <%= phrase %>\n<%- end -%>{REQUEST} | {CONTEXT} | {KNOWLEDGE}",
      'context_messages_size' => 10,
      'providers' => { 'anthropic' => { 'api_key' => 'fake', 'api_type' => 'anthropic' } },
      'settings' => { 'agent' => { 'provider' => 'anthropic', 'model' => 'fake', 'max_tokens' => 100 } }
    }
  end
end
