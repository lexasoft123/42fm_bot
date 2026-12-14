require 'minitest/autorun'
require 'active_support/core_ext/object/blank'
require 'active_support/core_ext/string/access'
require 'date'
require 'json'
require_relative '../lib/agent/read_dependencies'
require_relative '../lib/agent/tool_registry'
require_relative '../lib/agent/tools/calculate'

class AgentFactualGroundingTest < Minitest::Test
  SOURCE_KEY = 'knowledge_search {"query":"Marla"}'.freeze
  QUOTE = 'Marla restores old cassette decks.'.freeze

  def setup
    @dependencies = Agent::ReadDependencies.new
    @dependencies.record(:read, SOURCE_KEY, QUOTE)
  end

  def test_rejects_an_unsupported_appearance_in_the_actual_brief
    brief = 'A bald Marla wearing glasses works on a cassette deck.'
    calls = []
    actual = @dependencies.verify('read', 'Draw a comic about Marla using chat facts.',
                                  'generate_image', { 'prompt' => brief }) do |payload, instruction|
      calls << instruction
      assert_equal brief, JSON.parse(payload).fetch('arguments').fetch('prompt')
      JSON.generate(ready: false, missing: 'The source does not establish her appearance.')
    end

    assert_nil actual
    assert_equal 'The source does not establish her appearance.', @dependencies.missing
    assert_equal [Agent::ReadDependencies::VERIFY], calls
  end

  def test_approval_requires_evidence_even_with_supplied_creative_details
    request = 'Draw Marla using chat facts and give her round red glasses.'
    brief = 'Draw a neutral silhouette with round red glasses.'
    actual = @dependencies.verify('read', request, 'generate_image', { 'prompt' => brief }) do
      JSON.generate(ready: true, citation_ids: [])
    end
    assert_nil actual
  end

  def test_checks_exact_request_and_final_payload_against_opened_sources_once
    source = 'https://museum-example.org/report'
    conflicting_source = 'https://museum-example.org/statement'
    quote = 'The exhibition opened on Friday.'
    clarification = 'The preview occurred on Wednesday, but the public opening was on Friday.'
    brief = "Редакционная карточка с подписью «Выставка открылась в пятницу». Чёрный шрифт на белом фоне."
    request = 'Нарисуй иллюстрацию про открытие выставки по публикации музея.'
    @dependencies.record(:web, source, quote)
    @dependencies.record(:web, conflicting_source, clarification)
    calls = 0

    actual = @dependencies.verify('web', request, 'generate_image', { 'prompt' => brief }) do |payload, instruction|
      calls += 1
      data = JSON.parse(payload)
      assert_equal Agent::ReadDependencies::VERIFY, instruction
      assert_equal request, data.fetch('request')
      assert_equal 'generate_image', data.fetch('tool')
      assert_equal 'web', data.fetch('kind')
      assert_equal brief, data.fetch('arguments').fetch('prompt')
      assert_equal [
        { 'id' => 1, 'source' => source, 'quote' => quote },
        { 'id' => 2, 'source' => conflicting_source, 'quote' => clarification }
      ], data.fetch('source_spans')
      JSON.generate(ready: true, citation_ids: [1])
    end

    assert_equal 1, calls
    assert_equal [{ 'source' => source, 'quote' => quote }], actual
  end

  def test_out_of_turn_source_and_invented_quote_cannot_verify_a_local_action
    outcomes = [
      { ready: true, citations: [{ source: 'old turn', quote: QUOTE }] },
      { ready: true, citations: [{ source: SOURCE_KEY, quote: 'Marla plays in a jazz quartet.' }] },
      { ready: true, citation_ids: [2] }
    ]
    outcomes.each do |outcome|
      actual = @dependencies.verify('read', 'Use the saved fact about Marla.', 'set_rule', { 'content' => QUOTE }) do
        JSON.generate(outcome)
      end
      assert_nil actual
    end
  end

  def test_factual_gate_uses_only_the_current_prerequisite_scope
    @dependencies.record(:web, SOURCE_KEY, QUOTE)
    actual = @dependencies.verify('web', 'Make a comic about news.', 'generate_image', { 'prompt' => 'The exhibition opened' }) do
      flunk 'a current web request must not use chat memory as web evidence'
    end
    assert_nil actual

    actual = Agent::ReadDependencies.new.verify('read', 'Draw Marla using chat facts.', 'generate_image', { 'prompt' => QUOTE }) do
      flunk 'a new turn must not inherit evidence'
    end
    assert_nil actual
  end

  def test_mixed_dependency_requires_a_citation_from_each_kind
    url = 'https://museum.example/report'
    @dependencies.record(:web, url, 'The exhibition opened Friday.')
    verify = ->(&verdict) { @dependencies.verify('mixed', 'Use the news and chat fact.', 'generate_image', { 'prompt' => QUOTE }, &verdict) }

    assert_nil verify.call { JSON.generate(ready: true, citation_ids: [1]) }
    assert_equal [url, SOURCE_KEY], verify.call { JSON.generate(ready: true, citation_ids: [1, 2]) }.map { |ref| ref.fetch('source') }
  end

  def test_generic_read_action_retains_exact_citation_support
    actual = @dependencies.verify('read', 'Use the saved fact about Marla.', 'set_rule', { 'content' => QUOTE }) do
      JSON.generate(ready: true, citations: [{ source: SOURCE_KEY, quote: QUOTE }])
    end
    assert_equal [{ 'source' => SOURCE_KEY, 'quote' => QUOTE }], actual
  end

  def test_calculator_converts_before_comparing_and_supports_exact_decimal_totals
    calculator = Agent::ToolRegistry.find('calculate')
    assert_equal :read, calculator.effect
    ratio = calculator.handler.call({ 'operation' => 'divide', 'operands' => [171_041, 85.6, 508.5] }, {})
    assert_in_delta 3.93, Float(ratio), 0.01
    assert_equal '0.3', calculator.handler.call({ 'operation' => 'add', 'operands' => [0.1, 0.2] }, {})
    assert_match(/деление на ноль/, calculator.handler.call({ 'operation' => 'divide', 'operands' => [1, 0] }, {}))
    assert_match(/Ошибка вычисления/, calculator.handler.call({ 'operation' => 'add', 'operands' => ['1+1', 2] }, {}))
  end

end
