require_relative 'test_helper'
require 'yaml'
require 'tmpdir'
require 'ostruct'
require_relative '../lib/settings'
require_relative '../lib/gpt_master'

class ModelSettingsTest < BotTest
  ROOT = File.expand_path('..', __dir__)

  def setup
    super
    @settings = YAML.load_file(File.join(ROOT, 'config/settings.common.yml'))
  end

  def test_v2_history_budget_in_standalone_settings
    with_refuseless_config do |file, _|
      standalone = File.join(File.dirname(file), 'standalone.yml')
      config = Settings::REQUIRED_KEYS.to_h { |name| [name, {}] }
      File.write(standalone, config.to_yaml)
      Settings.load!(standalone)
      assert_equal @settings.dig('chat_gpt', 'agent_v2_history_chars'), Settings.chat_gpt.fetch('agent_v2_history_chars')

      [-1, '45', 301, nil].each do |seconds|
        config['chat_gpt']['first_answer_timeout_seconds'] = seconds
        File.write(standalone, config.to_yaml)
        assert_includes assert_raises(RuntimeError) { Settings.load!(standalone) }.message, 'first_answer_timeout_seconds'
      end
      config['chat_gpt']['first_answer_timeout_seconds'] = 0

      config['chat_gpt']['agent_v2_history_chars'] = 0
      File.write(standalone, config.to_yaml)
      Settings.load!(standalone)
      assert_equal 0, Settings.chat_gpt['agent_v2_history_chars']

      [-1, '3200'].each do |budget|
        config['chat_gpt']['agent_v2_history_chars'] = budget
        File.write(standalone, config.to_yaml)
        assert_match(/agent_v2_history_chars/, assert_raises(RuntimeError) { Settings.load!(standalone) }.message)
      end
    end
  end

  def test_agent_roles_use_refuseless_and_background_roles_stay_on_deepseek
    settings = @settings.dig('chat_gpt', 'settings')
    deepseek_roles = settings.select { |_name, cfg| cfg['provider'] == 'deepseek' }

    assert_equal %w[agent agent_router agent_vision], settings.select { |_, cfg| cfg['provider'] == 'refuseless' }.keys.sort
    %w[agent agent_router agent_vision].each do |role|
      assert_equal 'deepseek-v4.1-flash-abliterated', settings.dig(role, 'model')
    end
    assert_equal %w[knowledge knowledge_review], deepseek_roles.keys.sort
    deepseek_roles.each do |name, cfg|
      assert_equal 'deepseek-flash', cfg['model'], "#{name} must use the V4.1 Flash API id"
    end
  end

  def with_refuseless_config
    previous = Settings._settings
    key = ENV.delete('REFUSELESS_API_KEY')
    Dir.mktmpdir do |root|
      Dir.mkdir(File.join(root, 'config'))
      file = File.join(root, 'config/settings.yml')
      File.write(file, (Settings::REQUIRED_KEYS - @settings.keys).to_h { |name| [name, {}] }.to_yaml)
      File.write(file.sub('.yml', '.common.yml'), @settings.to_yaml)
      yield file, File.join(root, '.env')
    end
  ensure
    ENV['REFUSELESS_API_KEY'] = key
    Settings.instance_variable_set(:@_settings, previous)
  end

  def test_harness_personality_has_a_separate_plain_text_override
    with_refuseless_config do |file, _|
      Settings.load!(file)
      default = Settings.chat_gpt.fetch('harness_personality')
      assert_includes default, 'Сарказм, ирония, грубый юмор и русский мат'
      refute_includes default, 'Делай вид что знаешь'
      override = YAML.load_file(file)
      ['Сухой юмор', '', ['invalid']].each do |value|
        override['chat_gpt'] = { 'harness_personality' => value }
        File.write(file, override.to_yaml)
        if value.is_a?(String)
          Settings.load!(file)
          assert_equal value, Settings.chat_gpt['harness_personality']
          assert_equal @settings.dig('chat_gpt', 'agent_prompt'), Settings.chat_gpt['agent_prompt']
        else
          assert_includes assert_raises(RuntimeError) { Settings.load!(file) }.message, 'harness_personality'
        end
      end
    end
  end

  def test_refuseless_auth_request_and_pricing
    with_refuseless_config do |file, env|
      File.write(env, "UNRELATED_KEY=ignore\nREFUSELESS_API_KEY='local-test'\n")
      Settings.load!(file)
      gpt = GptMaster.new([], setting: 'agent')
      assert_equal 'Bearer local-test', gpt.send(:headers)['Authorization']
      assert_equal 'https://api.refuseless.com/v1/chat/completions', GptMaster.resolve_setting('agent')[:api_url]
      body = gpt.send(:build_body)
      assert_equal 'deepseek-v4.1-flash-abliterated', body[:model]
      assert_equal 'off', body[:reasoning_effort]
      refute body.key?(:thinking)
      assert_equal BigDecimal('58.9'), ApiUsage.compute_cost(body[:model], input: 1_000_000, output: 1_000_000,
                                                           cache_read: 1_000_000)
      ENV['REFUSELESS_API_KEY'] = 'compose-test'
      Settings.load!(file)
      assert_equal 'compose-test', GptMaster.resolve_setting('agent_vision')[:api_key]
      assert_nil GptMaster.resolve_setting('knowledge')[:api_key]
      Settings.chat_gpt['settings']['agent']['thinking']['type'] = 'enabled'
      assert_equal 'low', GptMaster.new([], setting: 'agent').send(:build_body)[:reasoning_effort]
      turn = GptMaster.new([], setting: 'agent', extended_thinking: false)
      assert_equal 'off', turn.send(:build_body)[:reasoning_effort]
    end
  end

  def test_missing_refuseless_key_fails_before_network_only_for_that_provider
    with_refuseless_config do |file, env|
      File.write(env, "REFUSELESS_API_KEY=  \n")
      Settings.load!(file)
      error = assert_raises(RuntimeError) { GptMaster.new([], setting: 'agent') }
      assert_includes error.message, 'REFUSELESS_API_KEY'
      assert GptMaster.new([], setting: 'knowledge')
    end
  end

  def test_thinking_modes_remain_role_specific
    settings = @settings.dig('chat_gpt', 'settings')

    assert_equal 'disabled', settings.dig('agent', 'thinking', 'type')
    assert_equal 'disabled', settings.dig('agent_vision', 'thinking', 'type')
    assert_equal 4096, settings.dig('agent', 'max_tokens')
    assert_equal 4096, settings.dig('agent_vision', 'max_tokens')
    assert_equal 'low', settings.dig('image_prompt', 'completion_options', 'openai', 'reasoning_effort')
    assert_equal 2048, settings.dig('image_prompt', 'completion_options', 'openai', 'max_completion_tokens')
  end

  def test_current_non_deepseek_roles_are_pinned
    settings = @settings.dig('chat_gpt', 'settings')

    assert_equal 'openai', settings.dig('image_prompt', 'provider')
    assert_equal 'gpt-6.2-sol', settings.dig('image_prompt', 'model')
    assert_equal 'text-embedding-3-small', settings.dig('embedder', 'model')
  end

  def test_agent_prompt_requires_authoritative_task_status
    prompt = @settings.dig('chat_gpt', 'agent_prompt')

    assert_includes prompt, 'Никогда не выдумывай состояние фоновой задачи'
    assert_includes prompt, 'самому свежему доверенному результату'
    assert_includes prompt, 'generated ещё не означает delivered'
    assert_includes prompt, 'task_status'
    assert_includes prompt, 'задача #ID'
    assert_includes prompt, 'не переноси статус одной задачи на другую'
  end

  def test_agent_prompt_prioritizes_truth_and_admits_uncertainty
    prompt = @settings.dig('chat_gpt', 'agent_prompt')

    assert_includes prompt, 'Сначала определи точную просьбу'
    assert_includes prompt, 'Сравнение, причину или прежнее состояние добавляй только при наличии в тексте'
    assert_includes prompt, 'Если известна часть ответа, дай её сразу'
    assert_includes prompt, 'Для недостающей детали достаточно «не знаю»'
    assert_includes prompt, 'Не выдумывай факты, источники, причины ошибок, задержек или поведения сервисов'
    assert_includes prompt, 'проверь утверждение и явно исправь ошибку'
    refute_includes prompt, 'Делай вид что знаешь ответы на все вопросы'
  end

  def test_agent_prompt_defaults_to_concise_non_repetitive_humor
    prompt = @settings.dig('chat_gpt', 'agent_prompt')

    assert_includes prompt, 'одна точная контекстная нелепость'
    assert_includes prompt, 'В переводе, пересказе, квитанции и сообщении об ошибке пиши прямо'
    assert_includes prompt, '1–3 предложения и примерно до 500 символов'
    assert_includes prompt, 'Избегай повторяющихся фраз'
  end

  def test_agent_prompt_limits_phrase_tool_to_explicit_requests
    prompt = @settings.dig('chat_gpt', 'agent_prompt')

    assert_includes prompt, 'Вызывай get_random_phrase только когда пользователь явно просит'
    assert_includes prompt, 'Не вызывай его для обычного абсурдного, риторического или шуточного запроса'
    refute_includes prompt, 'Если запрос абсурдный, риторический или просто хочешь пошутить — вызови get_random_phrase'
  end

  def test_unsolicited_trigger_replies_are_disabled
    assert_equal false, @settings.dig('replies', 'trigger_replies_enabled')
  end

  def test_agent_prompt_has_bounded_fact_search_policy
    prompt = @settings.dig('chat_gpt', 'agent_prompt')

    assert_includes prompt, 'Для явной просьбы исследовать интернет, актуального факта, медицины'
    assert_includes prompt, 'вызови google_search с предметом и вопросом'
    assert_includes prompt, 'Для частного разговора проверь историю чата'
    assert_includes prompt, 'Веб-задача выполняет эту проверку сама'
    assert_includes prompt, 'одного поиска и одной уточнённой попытки'
    assert_includes prompt, 'Если проверенных сведений нет, не подставляй оценки из памяти'
  end

  def test_agent_prompt_preserves_translation_contract
    prompt = @settings.dig('chat_gpt', 'agent_prompt')

    assert_includes prompt, 'Если пользователь просит перевод текста — переведи сам, без инструментов'
    assert_includes prompt, 'для перевода отдавай ТОЛЬКО результат'
  end

  def test_agent_prompt_preserves_supported_creative_intent_and_provider_outcomes
    prompt = @settings.dig('chat_gpt', 'agent_prompt')

    assert_includes prompt, 'Сохраняй смысл и тон поддерживаемых творческих запросов'
    assert_includes prompt, 'Для поддерживаемой просьбы нарисовать вызови generate_image'
    assert_includes prompt, 'сообщи известный этап и только подтверждённую причину'
    assert_includes prompt, 'Результат одной попытки действует для этой попытки'
  end
end
