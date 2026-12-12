require_relative 'test_helper'
require 'yaml'

class ModelSettingsTest < BotTest
  ROOT = File.expand_path('..', __dir__)

  def setup
    super
    @settings = YAML.load_file(File.join(ROOT, 'config/settings.common.yml'))
  end

  def test_all_active_deepseek_roles_use_v41_flash
    settings = @settings.dig('chat_gpt', 'settings')
    deepseek_roles = settings.select { |_name, cfg| cfg['provider'] == 'deepseek' }

    assert_equal %w[agent agent_vision knowledge knowledge_review], deepseek_roles.keys.sort
    deepseek_roles.each do |name, cfg|
      assert_equal 'deepseek-flash', cfg['model'], "#{name} must use the V4.1 Flash API id"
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
