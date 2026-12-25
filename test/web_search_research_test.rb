require 'minitest/autorun'
require 'minitest/mock'
require_relative '../lib/web_search/research'

class WebSearchResearchTest < Minitest::Test
  Result = Struct.new(:status, :sources)
  URL = 'https://example.org/pushkin'
  PAGE = 'Пушкин родился 6 июня 1799 года. В архиве также есть запись за 12 июля 1799 года.'

  def setup
    @requests = []
    @opens = []
    @model_calls = []
    @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
  end

  def search_result(*urls)
    Result.new(:ok, urls.map { |url| { url: url, title: 'api title', excerpt: 'raw provider snippet' } })
  end

  def answer(queries:, pages:, model: nil, query: 'Александр Пушкин дата рождения',
             question: 'Когда родился Александр Пушкин?', deadline: @deadline,
             answer_seconds: WebSearch::Research::FIRST_ANSWER_SECONDS)
    provider = Object.new
    fetcher = Object.new
    requests, opens = @requests, @opens
    provider.define_singleton_method(:search) do |value, kind:, deadline:|
      requests << [value, kind, deadline]
      queries.fetch(requests.length - 1)
    end
    fetcher.define_singleton_method(:page) do |url, deadline:|
      opens << [url, deadline]
      pages.fetch(url)
    end
    factory = lambda do |messages, **options|
      @model_calls << [messages, options]
      response = model.is_a?(Array) ? model.fetch(@model_calls.length - 1) : model
      refute_nil response, 'Unexpected model call'
      result = response.is_a?(GptMaster::CallOutcome) ? response :
        GptMaster::CallOutcome.new(status: :ok, text: JSON.generate(response))
      Struct.new(:call_with_outcome).new(result)
    end
    GptMaster.stub(:new, factory) do
      WebSearch::Research.new(provider: provider, fetcher: fetcher, answer_seconds: answer_seconds)
                         .answer(query: query, question: question, chat_id: 21, user_uid: 42, deadline: deadline)
    end
  end

  def claim(text, excerpt: PAGE, source_id: 1)
    { 'text' => text, 'excerpt' => excerpt, 'source_id' => source_id }
  end

  def test_answers_with_turn_local_sources_and_does_not_send_search_api_excerpts_to_model
    other = 'https://example.com/other'
    output = answer(
      queries: [search_result('file:///etc/hosts', URL + '#section', URL, other, 'https://example.net/unused')],
      pages: { URL => PAGE, other => 'Ещё одна открытая страница.' },
      model: { claims: [claim('Пушкин родился 6 июня 1799 года.')], partial: false }
    )
    assert_equal "Пушкин родился 6 июня 1799 года. [1]\n\nИсточники\n[1] #{URL}", output
    assert_equal [URL], @opens.map(&:first)
    assert_operator @opens.first.last, :<=, @deadline - WebSearch::Research::MIN_MODEL_TIME
    assert_equal 1, @requests.size
    model_messages, model_options = @model_calls.fetch(0)
    assert_equal [{ 'id' => 1, 'content' => PAGE }],
                 JSON.parse(model_messages.fetch(0).fetch(:content)).fetch('sources')
    refute_includes model_messages.to_json, 'raw provider snippet'
    refute_includes model_messages.to_json, URL
    refute model_options.fetch(:debug_dump)
    refute model_options.fetch(:report_errors)
    assert_operator model_options.fetch(:timeout), :<=, WebSearch::Research::FIRST_ANSWER_SECONDS
  end

  def test_reformulates_once_after_empty_first_results
    output = answer(
      queries: [Result.new(:empty, []), search_result(URL)], pages: { URL => PAGE },
      model: { claims: [claim('Пушкин родился 6 июня 1799 года.')], partial: false }
    )
    assert_includes output, '6 июня 1799 года'
    assert_equal [['Александр Пушкин дата рождения', :web, @deadline],
                  ['Когда родился Александр Пушкин?', :web, @deadline - WebSearch::Research::FINAL_ANSWER_RESERVE]], @requests
    assert_equal [URL], @opens.map(&:first)
  end

  def test_reserves_a_second_open_for_recovered_sources
    other = 'https://example.com/other'
    output = answer(
      queries: [search_result(URL), search_result(URL, other)],
      pages: { URL => nil, other => PAGE }, model: { claims: [claim('Пушкин родился 6 июня 1799 года.')], partial: false }
    )
    assert_equal [URL, other], @opens.map(&:first)
    assert_includes output, "[1] #{other}"
    refute_includes output, URL
  end

  def test_reformulation_can_recover_from_a_readable_page_without_relevant_content
    other = 'https://example.com/other'
    irrelevant = 'Первые статьи об авторе вышли в 1912 году.'
    output = answer(
      queries: [search_result(URL), search_result(other)], pages: { URL => irrelevant, other => PAGE },
      model: [
        { claims: [], partial: true },
        { claims: [claim('Пушкин родился 6 июня 1799 года.', source_id: 2)], partial: false }
      ]
    )
    assert_includes output, 'Пушкин родился 6 июня 1799 года. [2]'
    assert_includes output, "[2] #{other}"
    refute_includes output, URL
    assert_equal [URL, other], @opens.map(&:first)
    assert_equal [['Александр Пушкин дата рождения', :web, @deadline],
                  ['Когда родился Александр Пушкин?', :web, @deadline - WebSearch::Research::FINAL_ANSWER_RESERVE]], @requests
    assert_equal [1, 2], JSON.parse(@model_calls.last.first.fetch(0).fetch(:content))
                            .fetch('sources').map { |source| source['id'] }
  end

  def test_model_timeout_retry_can_use_another_page_in_the_existing_results
    other = 'https://example.com/archive'
    output = answer(queries: [search_result(URL, other)], pages: { URL => 'История архива.', other => PAGE },
                    model: [GptMaster::CallOutcome.new(status: :timeout),
                            { claims: [claim('Пушкин родился 6 июня 1799 года.', source_id: 2)], partial: false }])
    assert_includes output, 'Пушкин родился 6 июня 1799 года. [2]'
    assert_equal 1, @requests.size
  end

  def test_keeps_the_first_partial_extract_if_the_second_model_call_fails
    other = 'https://example.com/other'
    output = answer(
      queries: [search_result(URL), search_result(other)], pages: { URL => PAGE, other => 'Другая страница.' },
      model: [
        { claims: [claim('Пушкин родился 6 июня 1799 года.')], partial: true },
        GptMaster::CallOutcome.new(status: :transport_error)
      ]
    )
    assert_includes output, 'Пушкин родился 6 июня 1799 года. [1]'
    refute_match(/подтвердить/i, output)
    assert_includes output, "[1] #{URL}"
    refute_includes output, other
    assert_equal 2, @model_calls.size
  end

  def test_slower_models_get_a_longer_draft_and_a_reserved_final_answer_window
    other = 'https://example.com/archive'
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    answer(queries: [search_result(URL), search_result(other)], pages: { URL => PAGE, other => PAGE },
           model: [{ claims: [], partial: true }, { claims: [], partial: true }],
           deadline: deadline, answer_seconds: 12.0)

    assert_equal 12.0, @model_calls.first.last.fetch(:timeout)
    assert_equal deadline - 10.0, @requests.last.last
    assert_operator @opens.last.last, :<=, deadline - 10.0
  end

  def test_drops_wrong_ids_manufactured_excerpts_quotes_dates_numbers_and_urls
    output = answer(
      queries: [search_result(URL)], pages: { URL => PAGE },
      question: 'Александр Пушкин дата рождения',
      model: {
        claims: [
          claim('Пушкин родился 6 июня 1799 года.'),
          claim('Дата смерти неизвестна.', source_id: 99),
          claim('Пушкин родился в Москве.', excerpt: 'Москву указывает официальный архив.'),
          claim('В архиве написано: «точное время рождения»'),
          claim('Пушкин родился 6 июля 1799 года.'),
          claim('Пушкин родился 6 июня 1800 года.')
        ],
        partial: false
      }
    )
    assert_includes output, 'Пушкин родился 6 июня 1799 года. [1]'
    refute_match(/подтвердить/i, output)
    %w[смерти Москву точное июля 1800].each { |bad| refute_includes output, bad }

    @requests.clear
    output = answer(
      queries: [search_result(URL)], pages: { URL => PAGE },
      question: 'Александр Пушкин дата рождения',
      model: { claims: [claim('Произвольная ссылка https://other.example/unsafe')], partial: false }
    )
    assert_match(/\AРезультаты поиска\n/, output)
    refute_includes output, 'other.example'
  end

  def test_accepts_exact_quote_across_normalized_whitespace
    text = "Летопись сообщает: «Весна\n\nпришла рано»."
    output = answer(
      queries: [search_result(URL)], pages: { URL => text },
      question: 'Александр Пушкин дата рождения',
      model: { claims: [claim('Летопись сообщает: «Весна пришла рано».',
                              excerpt: 'Летопись сообщает: «Весна пришла рано».')], partial: true }
    )
    assert_includes output, '«Весна пришла рано». [1]'
    refute_match(/подтвердить/i, output)
  end

  def test_valid_same_year_excerpt_cannot_back_a_relation_or_subject_swap
    swap_page = 'Пушкин родился в 1799 году. Президент США Джордж Вашингтон умер в 1799 году.'
    output = answer(
      queries: [search_result(URL)], pages: { URL => swap_page },
      question: 'Александр Пушкин дата рождения',
      model: {
        claims: [
          claim('Пушкин стал президентом США в 1799 году.', excerpt: swap_page),
          claim('Джордж Вашингтон родился в 1799 году.', excerpt: swap_page),
          claim('Пушкин родился в 1799 году.', excerpt: swap_page)
        ],
        partial: false
      }
    )
    assert_includes output, 'Пушкин родился в 1799 году. [1]'
    refute_match(/подтвердить/i, output)
    refute_includes output, 'стал президентом'
    refute_includes output, 'Вашингтон родился'
  end

  def test_extract_and_excerpt_must_start_and_end_on_word_boundaries
    output = answer(
      queries: [search_result(URL)], pages: { URL => PAGE },
      question: 'Александр Пушкин дата рождения',
      model: {
        claims: [
          claim('Пушкин родился 6 июня 179', excerpt: PAGE),
          claim('ушкин родился 6 июня 1799 года.', excerpt: 'ушкин родился 6 июня 1799 года.')
        ],
        partial: false
      }
    )
    assert_match(/\AРезультаты поиска\n/, output)
    refute_includes output, 'ушкин родился'
  end

  def test_does_not_repeat_quota_or_expired_work
    out = answer(queries: [Result.new(:quota, [])], pages: {})
    assert_equal WebSearch::Research::STATUS_TEXT[:quota], out
    assert_equal 1, @requests.size
    assert_empty @opens
    assert_empty @model_calls

    @requests.clear
    out = answer(queries: [], pages: {}, deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1)
    assert_equal WebSearch::Research::STATUS_TEXT[:timeout], out
    assert_empty @requests
  end

  def test_model_failure_shows_readable_source_links_without_claiming_an_answer
    out = answer(
      queries: [search_result(URL)], pages: { URL => PAGE },
      model: GptMaster::CallOutcome.new(status: :transport_error)
    )
    assert_match(/\AРезультаты поиска\n/, out)
    assert_includes out, "[1] #{URL} api title"
    refute_includes out, PAGE
  end

  def test_reuses_readable_evidence_after_a_transient_model_failure
    output = answer(queries: [search_result(URL)], pages: { URL => PAGE }, model: [
      GptMaster::CallOutcome.new(status: :transport_error),
      { claims: [claim('Пушкин родился 6 июня 1799 года.')], partial: false }
    ])

    assert_includes output, 'Пушкин родился 6 июня 1799 года. [1]'
    assert_equal [URL], @opens.map(&:first)
    assert_equal 1, @requests.size
    assert_equal @model_calls.first.first, @model_calls.last.first
  end

  def test_failed_first_page_does_not_spend_the_search_retry_before_opening_the_next_candidate
    other = 'https://example.com/archive'
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    output = answer(queries: [search_result(URL, other)], pages: { URL => nil, other => PAGE },
                    model: { claims: [claim('Пушкин родился 6 июня 1799 года.')], partial: false })

    assert_includes output, "[1] #{other}"
    assert_equal [URL, other], @opens.map(&:first)
    assert_operator @opens.first.last - now, :<, WebSearch::Research::PAGE_OPEN_SECONDS + 0.1
    assert_equal 1, @requests.size
  end

  def test_leaves_room_to_open_a_refined_result_after_two_unreadable_pages
    second = 'https://example.com/archive'
    third = 'https://example.net/recovered'
    output = answer(queries: [search_result(URL, second), search_result(third)], pages: { URL => nil, second => nil, third => PAGE },
                    model: { claims: [claim('Пушкин родился 6 июня 1799 года.')], partial: false })

    assert_includes output, "[1] #{third}"
    assert_equal [URL, second, third], @opens.map(&:first)
    assert_operator @opens.last.last, :<=, @deadline - WebSearch::Research::FINAL_ANSWER_RESERVE
    assert_equal 2, @requests.size
  end

  def test_long_page_uses_relevant_late_passages_instead_of_truncating_the_answer
    passage = 'Apollo 11 landed on the Moon on July 20, 1969.'
    opening = 'NASA article index and overview. ' + 'Index contents navigation archive. ' * 200
    footer = 'Unrelated archive photos and biographies. ' * 120
    page = opening + passage + ' ' + footer
    output = answer(queries: [search_result(URL)], pages: { URL => page },
                    query: 'NASA Apollo 11 Moon landing date', question: 'Когда Аполлон-11 сел на Луну?',
                    model: { claims: [claim(passage, excerpt: passage)], partial: false })

    model_messages = @model_calls.first.first
    evidence = JSON.parse(model_messages.first.fetch(:content)).fetch('sources').first.fetch('content')
    assert_includes evidence, 'NASA article index and overview.'
    assert_includes evidence, passage
    assert_operator evidence.length, :<=, WebSearch::Research::PAGE_LIMIT
    assert_includes output, passage
  end

  def test_unreadable_pages_still_show_unverified_candidate_links
    out = answer(queries: [search_result(URL), search_result(URL)], pages: { URL => nil })

    assert_includes out, WebSearch::Research::NO_READABLE_PAGES
    assert_includes out, 'Результаты поиска'
    assert_includes out, "[1] #{URL}"
    assert_empty @model_calls
  end

  def test_historical_price_keeps_its_date_even_if_the_model_omits_it
    page = 'До 2023 года тариф составлял 100 рублей.'
    text = answer(queries: [search_result(URL), search_result(URL)], pages: { URL => page },
                  query: 'тариф на вход', question: 'Какой сейчас тариф на вход?',
                  model: { claims: [claim('100 рублей', excerpt: page)], partial: false })

    assert_includes text, page
    refute_match(/подтвердить/i, text)
  end

  def test_historical_price_keeps_its_date_when_the_evidence_passage_starts_mid_sentence
    price = 'тариф составлял 100 рублей.'
    historic = "До 2023 года #{price}"
    page = ('архив ' * 116) + "пояснения. #{historic} " + ('Сноска. ' * 650)

    text = answer(queries: [search_result(URL), search_result(URL)], pages: { URL => page },
                  query: 'тариф на вход', question: 'Какой сейчас тариф на вход?',
                  model: { claims: [claim(price, excerpt: price)], partial: false })

    assert_includes text, historic
    refute_match(/подтвердить/i, text)
  end
end
