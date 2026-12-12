require_relative 'test_helper'
require 'ostruct'
require 'logger'
require 'faraday'
require 'faraday/multipart'
require 'telegram/bot'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)
Settings.define_singleton_method(:google) { [{ 'api_key' => 'fake', 'cx_key' => 'fake' }] } unless Settings.respond_to?(:google)
Settings.define_singleton_method(:web_search) { { 'enabled' => true, 'api_key' => 'fake' } }
require_relative '../lib/gogolmogol'
require_relative '../lib/agent/tool_registry'
require_relative '../lib/agent/tools/google_search'
require_relative '../lib/task_runner'
require_relative '../lib/chat_context'
require_relative '../lib/task_handlers/agent_event_handler'
require_relative '../lib/task_handlers/web_search_handler'

class WebSearchHandlerTest < BotTest
  CHAT_ID = -99123
  THREAD_ID = 8
  REPLY_ID = 119

  def queue(kind: :web, web_query: nil, web_question: nil)
    WebSearch.enqueue(chat_id: CHAT_ID, user_uid: 123, message_id: REPLY_ID,
                      forum_thread_id: THREAD_ID, kind: kind, query: 'Ада Лавлейс',
                      question: 'Найди фото и проверь дату рождения',
                      web_query: web_query, web_question: web_question)
  end

  def test_queue_keeps_topic_and_deduplicates_an_inbound_message
    task = queue
    assert_equal task.id, queue.id
    assert_equal 'web_search', task.task_type
    assert_equal REPLY_ID, task.params_hash['message_id']
    assert_equal THREAD_ID, task.params_hash['forum_thread_id']
    assert_equal 'queued', task.lifecycle_phase
  end

  def test_research_followup_preserves_original_cutoff_only_for_matching_delivery
    original = 'Найди публикацию о фестивале до 1985 года'
    args = { chat_id: CHAT_ID, user_uid: 123, forum_thread_id: THREAD_ID, kind: :web, query: 'первый фестиваль' }
    parent = WebSearch.enqueue(**args, message_id: REPLY_ID, question: original)
    receipt = { 'message_id' => 2100 }
    parent.update!(params: parent.params_hash.merge('reply_receipt' => receipt).to_json)
    parent.mark_done!(receipt, delivery_status: 'delivered')
    Message.persist_bot_reply(chat_id: CHAT_ID, response: receipt, message_thread_id: THREAD_ID,
                              reply_to: REPLY_ID, body: '[Ответ веб-поиска]')
    follow = ->(id, text, **overrides) {
      task = WebSearch.enqueue(**args, message_id: id, reply_to_message_id: 2100, question: text, **overrides)
      task.mark_done!
      task.params_hash.fetch('question')
    }
    ['иди проверь', 'не РФ источники'].each_with_index do |text, n|
      question = follow.call(2200 + n, text)
      assert_includes question, original
      assert_includes question, text
    end
    assert_equal 'проверь', follow.call(2202, 'проверь', forum_thread_id: 55)
    assert_equal 'проверь', follow.call(2203, 'проверь', chat_id: CHAT_ID - 1)
    assert_equal 'проверь погоду', follow.call(2204, 'проверь погоду')
  end

  def test_answer_timeout_is_bounded_and_invalid_values_use_the_default
    { nil => 5.0, 'bad' => 5.0, 3 => 5.0, '8.5' => 8.5, 40 => 12.0 }.each do |raw, expected|
      Settings.stub(:web_search, { 'answer_timeout_seconds' => raw }) do
        assert_equal expected, WebSearch.answer_timeout_seconds
      end
    end
  end

  def test_cited_reply_is_delivered_and_reconciled_without_persisting_provider_data
    task = queue
    answer = "Родилась в 1815 году. [1]\n\nИсточники\n[1] https://example.com/ada"
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      { 'result' => { 'message_id' => 2100 } }
    end
    handler = WebSearchHandler.new
    handler.stub(:answer, answer) do
      assert_equal :done, handler.call(task, api)
    end
    recorded = BackgroundTask.find(task.id)
    assert_equal 'delivered', recorded.delivery_status
    assert_equal :done, handler.call(recorded, api)
    assert_equal 1, calls.size
    assert_includes calls.first[:text], 'Родилась в 1815 году. [1]'
    assert_equal ['https://example.com/ada'], calls.first[:entities].map { |entity| entity[:url] }
    assert_equal THREAD_ID, calls.first[:message_thread_id]
    assert_equal REPLY_ID, JSON.parse(calls.first[:reply_parameters])['message_id']
    assert_nil calls.first[:parse_mode]
    refute_includes recorded.params, 'example.com'
    row = Message.find_by!(chat_id: CHAT_ID, message_id: 2100)
    assert_equal THREAD_ID, row.message_thread_id
    assert_equal REPLY_ID, row.reply_to_message_id
    assert_equal '[Ответ веб-поиска]', row.body
  end

  def test_candidate_links_use_clickable_titles_with_utf16_offsets
    handler = WebSearchHandler.new
    url = 'https://example.com/ada'
    heading = "Результаты поиска\n"
    label = '[1] example.com — 🎙 Ада Лавлейс — архив'

    text, entities = handler.send(:telegram_reply, "#{heading}[1] #{url} 🎙 Ада Лавлейс — архив")

    assert_equal "#{heading}#{label}", text
    assert_equal [{ type: 'text_link', url: url, offset: heading.encode('UTF-16LE').bytesize / 2,
                    length: label.encode('UTF-16LE').bytesize / 2 }], entities
  end

  def test_rejected_photo_keeps_fallback_link_and_separate_factual_answer
    task = queue(kind: :photo, web_query: 'Ада Лавлейс дата рождения',
                 web_question: 'Когда родилась Ада Лавлейс?')
    url = 'https://example.com/ada_(portrait).jpg'
    temp = Tempfile.new(['search-test-', '.jpg'])
    candidate = { tmp: temp, mime: 'image/jpeg', link: url }
    provider = Object.new
    provider.define_singleton_method(:search) do |*|
      WebSearch::Provider::Result.new(status: :ok, sources: [{ url: url }])
    end
    fetcher = Object.new
    fetcher.define_singleton_method(:image) { |*| candidate }
    calls = []
    api = Object.new
    api.define_singleton_method(:sendPhoto) do |**args|
      calls << [:photo, args]
      raise 'Bad Request: IMAGE_PROCESS_FAILED'
    end
    api.define_singleton_method(:sendMessage) do |**args|
      calls << [:text, args]
      { 'result' => { 'message_id' => 2101 } }
    end
    research = Object.new
    research.define_singleton_method(:answer) do |**args|
      calls << [:research, args]
      'Родилась в 1815 году.'
    end

    WebSearch::Provider.stub(:new, provider) do
      WebSearch::PublicFetch.stub(:new, fetcher) do
        WebSearch::Research.stub(:new, research) do
          assert_equal :done, WebSearchHandler.new.call(task, api)
        end
      end
    end
    assert_equal %i[photo research text], calls.map(&:first)
    assert_equal THREAD_ID, calls.first.last[:message_thread_id]
    assert_equal 'Когда родилась Ада Лавлейс?', calls[1].last[:question]
    assert_includes calls.last.last[:text], 'Родилась в 1815 году.'
    assert_includes calls.last.last[:text], 'Telegram отклонил'
    assert_equal [url], calls.last.last[:entities].map { |entity| entity[:url] }
    assert temp.closed?
    refute_includes BackgroundTask.find(task.id).params, url
  ensure
    temp&.close!
  end

  def test_unconfirmed_reply_is_not_sent_again_on_restart
    task = queue
    task.update!(params: task.params_hash.merge('reply_started' => true).to_json)
    api = Object.new
    result = WebSearchHandler.new.call(BackgroundTask.find(task.id), api)
    assert_equal :failed, result
    assert_equal 'unknown', BackgroundTask.find(task.id).delivery_status
  end

  def test_worker_retries_a_failed_tls_handshake_without_repeating_the_search
    task = queue
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      raise Faraday::SSLError, 'SSL_connect state=error: unexpected eof' if calls.one?
      OpenStruct.new(message_id: 2208)
    end
    handler = WebSearchHandler.new
    searches = 0
    answer = ->(*) { searches += 1; 'Ответ с источниками' }

    handler.stub(:answer, answer) do
      assert_equal :done, handler.call(task, api)
    end

    assert_equal 1, searches
    assert_equal 2, calls.length
    assert_equal calls.first, calls.last
    assert_equal 'delivered', task.reload.delivery_status
  end

  def test_worker_reports_uncertain_reply_delivery_in_the_originating_topic
    task = queue
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      raise Net::ReadTimeout if calls.one?
      OpenStruct.new(message_id: 2202)
    end
    runner = TaskRunner.new(api)
    handler = WebSearchHandler.new
    handler.stub(:answer, 'Ответ с источниками') do
      WebSearchHandler.stub(:new, -> { handler }) { runner.process_one(task.id) }
    end

    failed = BackgroundTask.find(task.id)
    assert_equal 'unknown', failed.delivery_status
    event = BackgroundTask.find_by!(parent_task_id: task.id, task_type: 'agent_event')
    assert_equal 'web_search_reply_delivery', event.params_hash['event_type']
    assert_equal 'search_reply_unconfirmed', event.params_hash['failure_reason']
    assert_equal THREAD_ID, event.params_hash['forum_thread_id']
    runner.process_one(event.id)
    assert_equal [THREAD_ID, THREAD_ID], calls.map { |args| args[:message_thread_id] }
    assert_includes calls.last[:text], 'Не могу подтвердить'
    assert_equal THREAD_ID, Message.find_by!(message_id: 2202).message_thread_id
    runner.process_one(task.id)
    runner.process_one(event.id)
    assert_equal 2, calls.length
  end

  def test_worker_records_confirmed_delivery_with_failed_persistence_without_sending_a_failure_notice
    task = queue
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      OpenStruct.new(message_id: 2203)
    end
    runner = TaskRunner.new(api)
    handler = WebSearchHandler.new
    handler.stub(:answer, 'Ответ с источниками') do
      Message.stub(:persist_bot_reply, nil) do
        WebSearchHandler.stub(:new, -> { handler }) { task.max_attempts.times { runner.process_one(task.id) } }
      end
    end

    failed = BackgroundTask.find(task.id)
    assert_equal 'failed', failed.status
    assert_equal 'delivered', failed.delivery_status
    event = BackgroundTask.find_by!(parent_task_id: task.id, task_type: 'agent_event')
    assert_equal 'search_reply_persistence_failed', event.params_hash['failure_reason']
    assert_equal THREAD_ID, event.params_hash['forum_thread_id']
    assert event.params_hash['user_notified']
    runner.process_one(event.id)
    assert_equal 'done', BackgroundTask.find(event.id).status
    assert_equal 1, calls.length
  end

  def test_worker_reports_definite_rejection_without_claiming_search_failed
    task = queue
    calls = []
    response = OpenStruct.new(body: { error_code: 400, description: 'Bad Request' }.to_json,
                              status: 400,
                              env: OpenStruct.new(url: 'https://api.telegram.org/botTOKEN/sendMessage'))
    rejection = Telegram::Bot::Exceptions::ResponseError.new(response: response)
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      raise rejection if calls.one?
      OpenStruct.new(message_id: 2204)
    end
    runner = TaskRunner.new(api)
    handler = WebSearchHandler.new
    handler.stub(:answer, 'Ответ с источниками') do
      WebSearchHandler.stub(:new, -> { handler }) { runner.process_one(task.id) }
    end

    assert_equal 'failed', BackgroundTask.find(task.id).delivery_status
    event = BackgroundTask.find_by!(parent_task_id: task.id, task_type: 'agent_event')
    runner.process_one(event.id)
    assert_equal 'search_reply_rejected', event.params_hash['failure_reason']
    assert_equal THREAD_ID, calls.last[:message_thread_id]
    assert_equal 'Telegram отклонил сообщение с ответом веб-поиска.', calls.last[:text]
  end

  def test_worker_does_not_retry_an_ambiguous_search_delivery_notice
    task = queue
    task.mark_failed!('search_reply_unconfirmed', delivery_status: 'unknown')
    event = Agent::ErrorReporter.report_task_failure(task)
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      raise Net::ReadTimeout
    end
    runner = TaskRunner.new(api)
    runner.process_one(event.id)
    assert_equal 'retrying', BackgroundTask.find(event.id).lifecycle_phase
    runner.process_one(event.id)
    assert_equal 1, calls.length
    assert_equal THREAD_ID, calls.first[:message_thread_id]
    assert_equal 'unknown', BackgroundTask.find(event.id).delivery_status
  end

  def test_worker_can_send_the_notice_after_a_failed_pre_send_checkpoint
    task = queue
    task.mark_failed!('search_reply_unconfirmed', delivery_status: 'unknown')
    event = Agent::ErrorReporter.report_task_failure(task)
    event.define_singleton_method(:update!) do |attributes|
      raise ActiveRecord::StatementInvalid, 'checkpoint failed' if attributes[:lifecycle_phase] == 'delivering'
      super(attributes)
    end
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      OpenStruct.new(message_id: 2205)
    end
    handler = AgentEventHandler.new
    assert_equal :pending, handler.call(event, api)
    assert_empty calls
    retry_event = BackgroundTask.find(event.id)
    refute retry_event.params_hash['notice_started']
    assert_equal 'pending', retry_event.delivery_status
    assert_equal :done, handler.call(retry_event, api)
    assert_equal [THREAD_ID], calls.map { |args| args[:message_thread_id] }
  end

  def test_worker_recovers_an_acknowledged_notice_after_its_first_receipt_write_fails
    task = queue
    task.mark_failed!('search_reply_unconfirmed', delivery_status: 'unknown')
    event = Agent::ErrorReporter.report_task_failure(task)
    event.define_singleton_method(:update!) do |attributes|
      raise ActiveRecord::StatementInvalid, 'receipt checkpoint failed' if attributes[:lifecycle_phase] == 'persisting_delivery'
      super(attributes)
    end
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      OpenStruct.new(message_id: 2206)
    end
    handler = AgentEventHandler.new
    assert_equal :pending, handler.call(event, api)
    retry_event = BackgroundTask.find(event.id)
    assert_equal 2206, retry_event.params_hash.dig('reply_receipt', 'message_id')
    assert_equal 'delivered', retry_event.delivery_status
    assert_equal :done, handler.call(retry_event, api)
    assert_equal [THREAD_ID], calls.map { |args| args[:message_thread_id] }
    assert_equal THREAD_ID, Message.find_by!(message_id: 2206).message_thread_id
  end

  def test_worker_recovers_an_acknowledged_result_after_its_first_receipt_write_fails
    task = queue
    task.define_singleton_method(:update!) do |attributes|
      raise ActiveRecord::StatementInvalid, 'receipt checkpoint failed' if attributes[:lifecycle_phase] == 'persisting_delivery'
      super(attributes)
    end
    calls = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**args|
      calls << args
      OpenStruct.new(message_id: 2207)
    end
    handler = WebSearchHandler.new
    handler.stub(:answer, 'Ответ с источниками') { assert_equal :pending, handler.call(task, api) }
    retry_task = BackgroundTask.find(task.id)
    assert_equal 2207, retry_task.params_hash.dig('reply_receipt', 'message_id')
    assert_equal 'delivered', retry_task.delivery_status
    assert_equal :done, handler.call(retry_task, api)
    assert_equal [THREAD_ID], calls.map { |args| args[:message_thread_id] }
    assert_equal THREAD_ID, Message.find_by!(message_id: 2207).message_thread_id
  end
end
