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

  def test_audit_can_reject_invented_appearance_even_when_brief_mentions_a_supported_hobby
    brief = 'A bald Marla wearing glasses works on a cassette deck.'
    calls = []
    actual = @dependencies.verify('read', 'Draw a comic about Marla using chat facts.',
                                  'generate_image', { 'prompt' => brief }) do |payload, instruction|
      calls << instruction
      assert_equal brief, JSON.parse(payload).fetch('arguments').fetch('prompt')
      if instruction == Agent::ReadDependencies::IMAGE_READ_VERIFY
        evidence_inventory('Marla wearing glasses', 'works on a cassette deck')
      else
        JSON.generate(supported: false, missing: 'The source does not establish her appearance.')
      end
    end

    assert_nil actual
    assert_equal 'The source does not establish her appearance.', @dependencies.missing
    assert_equal [Agent::ReadDependencies::IMAGE_READ_VERIFY, Agent::ReadDependencies::IMAGE_READ_AUDIT], calls
  end

  def test_missing_claim_check_cannot_authorize_an_image
    actual = @dependencies.verify('read', 'Draw Marla using chat facts.', 'generate_image',
                                  { 'prompt' => 'Marla restores old cassette decks and wears glasses.' }) do |_, instruction|
      if instruction == Agent::ReadDependencies::IMAGE_READ_VERIFY
        evidence_inventory('restores old cassette decks', 'wears glasses')
      else
        JSON.generate(supported: true, checks: [{ claim: 1, references: [1] }])
      end
    end

    assert_nil actual
  end

  def test_confirmed_hobby_and_user_supplied_design_can_be_used_with_fictional_staging
    request = 'Draw Marla using chat facts and give her round red glasses.'
    brief = 'Draw Marla fixing an old cassette deck, wearing round red glasses, on a stage floating above clouds.'
    actual = @dependencies.verify('read', request, 'generate_image', { 'prompt' => brief }) do |_, instruction|
      if instruction == Agent::ReadDependencies::IMAGE_READ_VERIFY
        evidence_inventory('fixing an old cassette deck', 'wearing round red glasses', 'a stage floating above clouds')
      else
        JSON.generate(supported: true, checks: [
          { claim: 1, references: [1] },
          { claim: 2, references: [], user_quote: 'give her round red glasses' },
          { claim: 3, references: [], illustrative: true }
        ])
      end
    end

    assert_equal [{ 'source' => SOURCE_KEY, 'quote' => QUOTE }], actual
  end

  def test_image_brief_must_use_at_least_one_retrieved_fact
    request = 'Draw Marla using chat facts and give her round red glasses.'
    brief = 'Draw a neutral silhouette with round red glasses.'
    actual = @dependencies.verify('read', request, 'generate_image', { 'prompt' => brief }) do |_, instruction|
      if instruction == Agent::ReadDependencies::IMAGE_READ_VERIFY
        evidence_inventory('round red glasses', 'a neutral silhouette')
      else
        JSON.generate(supported: true, checks: [
          { claim: 1, references: [], user_quote: 'give her round red glasses' },
          { claim: 2, references: [], illustrative: true }
        ])
      end
    end

    assert_nil actual
  end

  def test_web_illustration_can_select_exact_passages_and_claims_by_index
    source = 'https://museum-example.org/report'
    quote = 'The exhibition opened on Friday.'
    claim = 'По данным museum-example.org, выставка открылась в пятницу.'
    brief = "Сделай редакционную карточку с подписью «#{claim}»."
    @dependencies.record(:web, source, quote)
    actual = @dependencies.verify('web', 'Нарисуй иллюстрацию к докладу.', 'generate_image', { 'prompt' => brief }) do |payload, instruction|
      data = JSON.parse(payload)
      if instruction == Agent::ReadDependencies::ILLUSTRATION_WEB_VERIFY
        assert_equal({ 'id' => 1, 'text' => claim }, data.fetch('argument_spans').first)
        assert_equal({ 'id' => 1, 'source' => source, 'quote' => quote }, data.fetch('source_spans').first)
        JSON.generate(ready: true, claim_ids: [1, 2], citation_ids: [1])
      else
        assert_equal brief, data.fetch('arguments').fetch('prompt')
        assert_equal [claim], data.fetch('claims')
        JSON.generate(supported: true, checks: [{ claim: 1, references: [1] }])
      end
    end
    assert_equal [{ 'source' => source, 'quote' => quote }], actual
  end

  def test_web_illustration_rejects_an_index_outside_the_opened_sources
    @dependencies.record(:web, 'https://example.org/report', 'The exhibition opened on Friday.')
    actual = @dependencies.verify('web', 'Draw an illustration.', 'generate_image', { 'prompt' => 'The exhibition opened on Friday.' }) do |_, instruction|
      assert_equal Agent::ReadDependencies::ILLUSTRATION_WEB_VERIFY, instruction
      JSON.generate(ready: true, claim_ids: [1], citation_ids: [2])
    end
    assert_nil actual
  end

  def test_web_illustration_does_not_require_a_citation_for_typography
    source = 'https://museum-example.org/report'
    quote = 'The exhibition opened on Friday.'
    claim = 'По данным museum-example.org, выставка открылась в пятницу.'
    brief = "#{claim}\nЧёрный шрифт на белом фоне."
    @dependencies.record(:web, source, quote)

    [true, false].each do |fact_has_reference|
      actual = @dependencies.verify('web', 'Нарисуй иллюстрацию.', 'generate_image', { 'prompt' => brief }) do |_, instruction|
        if instruction == Agent::ReadDependencies::ILLUSTRATION_WEB_VERIFY
          JSON.generate(ready: true, claim_ids: [1, 2], citation_ids: [1])
        else
          fact_check = fact_has_reference ? { claim: 1, references: [1] } : { claim: 1, references: [], illustrative: true }
          JSON.generate(supported: true, checks: [fact_check, { claim: 2, references: [], illustrative: true }])
        end
      end
      assert_equal [{ 'source' => source, 'quote' => quote }], actual if fact_has_reference
      assert_nil actual unless fact_has_reference
    end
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

  private

  def evidence_inventory(*claims)
    JSON.generate(ready: true, claims: claims, citations: [{ source: SOURCE_KEY, quote: QUOTE }])
  end
end
