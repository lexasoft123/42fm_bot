require 'ostruct'
require_relative 'test_helper'
require_relative '../lib/chat_context'
require_relative '../lib/embedding_service'
require_relative '../lib/knowledge_base'
require_relative '../lib/agent/tool_result'
require_relative '../lib/agent/tool_registry'
require_relative '../lib/agent/tools/task_status'
require_relative '../lib/task_runner'
require_relative '../lib/task_handlers/hindsight_memory_handler'
require 'tmpdir'

class HindsightSkillsTest < BotTest
  def setup
    super
    Settings.define_singleton_method(:knowledge) { {} } unless Settings.respond_to?(:knowledge)
    Settings.define_singleton_method(:_settings) { self } unless Settings.respond_to?(:_settings)
  end

  def test_native_ranking_keeps_semantic_prior_and_rewards_distinct_words_and_exact_handles
    rows = ['mirafm2 первый эфир', 'Ведущая @mirafm первый эфир на Маяке', 'Новости', 'mirafm2 отвечает'].each_with_index.map do |body, i|
      OpenStruct.new(id: i, topic: 'Радио', content: body)
    end
    assert_equal rows, HindsightFactRanker.rank('программа дня', rows)
    assert_equal rows[1], HindsightFactRanker.rank('@mirafm первый эфир на Маяке', rows).first
    assert_equal rows[0], HindsightFactRanker.rank('@mirafm2', rows).first
    bare = OpenStruct.new(topic: 'Coffee', content: 'Кофе')
    handle = OpenStruct.new(topic: 'Радио', content: '@coffee ведёт эфир')
    assert_equal handle, HindsightFactRanker.rank('@coffee', [bare, handle]).first
    assert_empty HindsightFactRanker.rank('эфир', [])
  end

  def test_answer_overlap_excludes_the_question_and_does_not_claim_paraphrases
    rows = [OpenStruct.new(id: 1, content: 'Первый эфир Лады начался после заката'),
            OpenStruct.new(id: 2, content: 'Первый эфир Лады был в субботу')]
    rows.each { |r| r.topic = 'Лада' }
    clipped = HindsightFactRanker.visible(rows, 20)
    assert_equal [1], clipped.keys
    assert_empty HindsightFactRanker.overlap('Он начался после заката.', '', clipped)
    rows = HindsightFactRanker.visible(rows, 2000)
    assert_equal [1], HindsightFactRanker.overlap('Он начался после заката.', 'Первый эфир Лады', rows)
    assert_empty HindsightFactRanker.overlap('Первый эфир Лады', 'Первый эфир Лады', rows)
    assert_empty HindsightFactRanker.overlap('Вечером.', '', rows)
  end

  def test_native_facts_feed_context_and_search_without_embedding_and_preserve_rank
    settings = { 'hindsight_chat_id' => 20, 'hindsight_fact_search' => true, 'top_k' => 2 }
    rows = %w[Лада Мира].map { |name| Knowledge.create!(chat_id: 20, topic: 'Студия', content: "#{name} ведёт эфир.") }
    refs = rows.reverse.map { |r| [r.id, Digest::SHA256.hexdigest(r.topic + "\0" + r.content)] }
    context = Object.new.extend(ChatContext)
    queries = []
    reply = lambda do |_path, &exchange|
      socket = StringIO.new
      socket.define_singleton_method(:gets) do |_limit|
        request = JSON.parse(string)
        queries << request['question']
        JSON.generate(status: 'ok', chat_id: 20, sources: refs) + "\n"
      end
      exchange.call(socket)
    end
    Settings.stub(:knowledge, settings) do
      UNIXSocket.stub(:open, reply) do
        EmbeddingService.stub(:embed, ->(*) { flunk 'Native fact lookups must not use the SQLite embedder' }) do
          assert_equal rows.reverse.map(&:content), JSON.parse(context.get_relevant_knowledge('Кто ведёт эфир?', 20)).map { |f| f['fact'] }
          assert_equal [rows.first], KnowledgeBase.search('эфир', chat_id: 20, offset: 1)
          refs.clear
          assert_empty KnowledgeBase.search('незнакомая тема', chat_id: 20)
        end
      end
    end
    assert_equal ['Кто ведёт эфир?', 'эфир', 'незнакомая тема'], queries
  end

  def test_native_facts_fall_back_on_socket_failure_and_stay_scoped
    settings = { 'hindsight_chat_id' => 20, 'hindsight_fact_search' => true }
    socket_opens = 0
    embeds = []
    Settings.stub(:knowledge, settings) do
      UNIXSocket.stub(:open, ->(*) { socket_opens += 1; raise Errno::ENOENT }) do
        EmbeddingService.stub(:embed, ->(query) { embeds << query; nil }) do
          assert_empty KnowledgeBase.search('эфир', chat_id: 20, hindsight_query: "эфир\nЦитата участника")
          assert_empty KnowledgeBase.search('спорт', chat_id: 21)
        end
      end
    end
    assert_equal 1, socket_opens
    assert_equal %w[эфир спорт], embeds
  end

  def test_compact_telegram_format_keeps_sources_and_utf16_offsets
    rendered = HindsightReply.telegram("# 🧠 Вывод\n**Лада** любит `рок`. " + 'Подробность. ' * 70 + "\n\nФакты чата: #81")
    assert rendered[:text].start_with?("🧠 Вывод\nЛада любит рок.")
    assert rendered[:text].end_with?('Факты чата: #81')
    assert_operator rendered[:text].length, :<, 630
    assert_equal [{type: 'bold', offset: 0, length: 8}, {type: 'bold', offset: 9, length: 4},
                  {type: 'code', offset: 20, length: 3}], rendered[:entities]
  end

  def test_clause_retrieval_preserves_full_question_results_and_adds_live_facts
    q = 'Какой цвет выбрала Лада и какую песню она спела?'
    assert_equal ['Какой цвет выбрала Лада', 'какую песню она спела?'], HindsightMemory.clauses(q)
    assert_nil HindsightMemory.clauses('Какой чай и кофе выбрали?')
    assert_nil HindsightMemory.clauses('Нашёл билет и какую-то книгу?')
    rows = %w[синий романс].map { |text| Knowledge.create!(chat_id: 20, topic: 'сцена', content: text, source: 'manual') }
    other = Knowledge.create!(chat_id: 10, topic: 'ночь', content: 'джаз', source: 'manual')
    initial = [{topic: rows.first.topic, fact: rows.first.content}].to_json
    queries = []
    lookup = lambda do |query, chat_id:, top_k:|
      assert_equal [20, 2], [chat_id, top_k]
      queries << query
      [rows.fetch(queries.size-1)]
    end
    raw = KnowledgeBase.stub(:search, lookup) { HindsightMemory.augment(q, 20, initial) }
    assert_equal HindsightMemory.clauses(q), queries
    entries = JSON.parse(raw)
    assert_equal rows.map(&:content), entries.map { |r| r['fact'] }
    entries << {'topic'=>other.topic, 'fact'=>other.content}
    entries << {'topic'=>rows.last.topic, 'fact'=>'invented'}
    rows.first.update!(deleted_at: Time.now)
    assert_equal [[rows.last.id, Digest::SHA256.hexdigest(rows.last.topic + "\0" + rows.last.content)]],
      HindsightMemory.context_refs(entries.to_json, 20)
  end

  def test_billing_outage_falls_back_without_queueing_and_expires
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(HindsightMemory::DIRECTORY)
        ctx = { chat_id: 20, user_initiated: true, message_id: 12, original_request_text: 'Что помнит чат?' }
        HindsightMemory.stub(:configured_chat?, ->(id) { id == 20 }) do
          marker = File.join(HindsightMemory::DIRECTORY, '.provider-402-20')
          assert HindsightMemory.available_for_lookup?(20)
          FileUtils.touch(marker)
          assert HindsightMemory.enabled?(20), 'already completed results remain deliverable'
          refute HindsightMemory.available_for_lookup?(20)
          assert_includes HindsightMemory.enqueue('recall', ctx), 'knowledge_search'
          assert_equal 0, BackgroundTask.count
          File.utime(Time.now-301, Time.now-301, marker)
          assert HindsightMemory.available_for_lookup?(20)
          pause = File.join(HindsightMemory::DIRECTORY, '.pause-lookup-20')
          FileUtils.touch(pause)
          assert HindsightMemory.enabled?(20)
          refute HindsightMemory.available_for_lookup?(20, now: Time.now+86_400)
          assert_includes HindsightMemory.enqueue('recall', ctx), 'knowledge_search'
          assert_equal 0, BackgroundTask.count
          File.unlink(pause)
          assert HindsightMemory.available_for_lookup?(20)
          refute HindsightMemory.available_for_lookup?(10)
        end
      end
    end
  end

  def test_reply_author_request_retains_original_question_and_reply_edge
    ctx = { chat_id: 20, user_initiated: true, message_id: 12, memory_question: 'А где он играл и когда?',
            reply_to_message_id: 10, forum_thread_id: 7, recall_subject: 'Слова другого человека' }
    HindsightMemory.stub(:enabled?, true) do
      HindsightMemory.stub(:available_for_lookup?, true) do
        HindsightMemory.enqueue('recall', ctx, reply_author_question: 'Где играл автор?')
      end
    end
    params = BackgroundTask.last.params_hash
    assert_equal ctx[:memory_question], params['question']
    assert_equal 'Где играл автор?', params['reply_author_question']
    assert_equal [12,10,7], params.values_at('origin','reply_author_message_id','forum_thread_id')
    refute params.key?('recall_subject')
  end

  def test_unresolved_profile_renders_only_the_subject_question
    task = BackgroundTask.create!(chat_id: 20, task_type: 'hindsight_memory',
      params: { mode: 'recall', question: 'Досье на Сову' }.to_json)
    result = { 'chat_id' => 20, 'status' => 'ok', 'clarification' => 'profile_subject',
               'answer' => 'Непроверенный профиль', 'sources' => [] }
    assert_equal 'О ком собрать досье? Укажи @ник участника или попроси досье в ответ на его сообщение.',
                 HindsightMemory.render(task, result)
    assert_equal 'Попроси досье в ответ на сообщение этого участника.',
                 HindsightMemory.render(task, result.merge('clarification' => 'profile_reply'))
    assert_equal HindsightMemory::MISS, HindsightMemory.render(task, result.except('clarification'))
    assert_equal HindsightMemory::OFFLINE, HindsightMemory.render(task, result.merge('chat_id' => 9))
  end

  def test_definition_miss_asks_for_usage_without_repeating_an_unsupported_answer
    task = BackgroundTask.create!(chat_id: 20, task_type: 'hindsight_memory',
      params: { mode: 'recall', question: 'Что означает «лунозвон»?' }.to_json)
    result = { 'chat_id' => 20, 'status' => 'ok', 'answer' => 'Выдумка', 'sources' => [] }
    assert_equal 'В фактах чата определения нет. В какой фразе встретилось это слово?', HindsightMemory.render(task, result)
    assert_equal HindsightMemory::MISS, HindsightMemory.render(task, result.merge('sources' => [nil]))
    assert_equal HindsightMemory::OFFLINE, HindsightMemory.render(task, result.merge('chat_id' => 9))
  end

  def test_scoped_queue_and_delivery
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(HindsightMemory::DIRECTORY)
        Settings.define_singleton_method(:knowledge) { { 'hindsight_chat_id' => 20 } }
        ctx = { chat_id: 20, user_initiated: true, message_id: 12, forum_thread_id: 7,
                original_request_text: 'Бот, что помнит чат?', memory_question: 'что помнит чат?', request_text: 'augmented text' }
        assert_equal HindsightMemory::OFFLINE, HindsightMemory.enqueue('recall', ctx.merge(chat_id: 10))
        assert_equal HindsightMemory::OFFLINE, HindsightMemory.enqueue('recall', ctx.merge(user_initiated: false))
        2.times { HindsightMemory.enqueue('reflect', ctx) }
        assert_equal 1, BackgroundTask.count
        task = BackgroundTask.first
        assert_equal ctx[:memory_question], task.params_hash['question']
        handler = HindsightMemoryHandler.new
        assert_equal :pending, handler.call(task, nil)
        row = Knowledge.create!(chat_id: 20, topic: 'alias', content: 'Лада', source: 'manual')
        result = { 'chat_id' => 20, 'status' => 'ok', 'answer' => 'Лада', 'sources' =>
          [[row.id, Digest::SHA256.hexdigest("alias\0Лада")]] }
        assert_includes HindsightMemory.render(task, result), "##{row.id}"
        assert_equal HindsightMemory::MISS, HindsightMemory.render(task, result.merge('sources' => [nil]))
        row.update!(deleted_at: Time.now)
        File.write(HindsightMemory.result_path(task), result.to_json)
        api = Object.new
        calls = []
        api.define_singleton_method(:sendMessage) { |**params| calls << params; { message_id: 77 } }
        assert_equal :done, handler.call(task, api)
        assert_equal [HindsightMemory::MISS, 7, 12], [calls.first[:text], calls.first[:message_thread_id], calls.first.dig(:reply_parameters, :message_id)]
        saved = Message.find_by!(chat_id: 20, message_id: 77)
        assert_equal [HindsightMemory::MISS, 12, 7], [saved.body, saved.reply_to_message_id, saved.message_thread_id]
        # Simulate restart after Telegram acknowledged, before local persistence.
        saved.destroy!
        assert_equal :done, handler.call(task.reload, api)
        assert_equal 1, calls.size
        assert_equal 12, Message.find_by!(chat_id: 20, message_id: 77).reply_to_message_id
        refute File.exist?(HindsightMemory.result_path(task))
        task.mark_failed!('failed', delivery_status: 'failed')
        repeat = HindsightMemory.enqueue('reflect', ctx)
        assert_equal 'failed', repeat.action_status
        assert_equal task.id, repeat.task_id
      ensure
        Settings.singleton_class.remove_method(:knowledge)
      end
    end
  end
end
