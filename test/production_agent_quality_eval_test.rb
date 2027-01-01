# Each case runs in isolation. Several of the underlying suites install
# different provider and Telegram doubles at file scope.
case ENV['BOT_QUALITY_EVAL_FIXTURES']
when 'agent'
  require_relative 'agent_test'
  # The first require runs settings initializers. Load them before RunnerTest installs its fixtures.
  require_relative '../lib/message_responder'

  class RunnerTest
    # Set PARALLEL_READ_MODEL_CONFIG to a local settings file to exercise the
    # configured provider. Tool definitions and choice remain unrestricted.
    def test_parallel_web_and_recall_answer_together
      require 'tmpdir'
      live = ENV['PARALLEL_READ_MODEL_CONFIG']
      if live
        Object.send(:remove_const, :GptMaster)
        Object.const_set(:GptMaster, @original_gpt_master)
        overrides = YAML.load_file(live).fetch('chat_gpt')
        config = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__))
        config['chat_gpt']['providers'].each { |name, provider| provider.merge!(overrides.fetch('providers', {}).fetch(name, {})) }
        # Match Settings.load! when the configured provider uses the environment.
        key = ENV['REFUSELESS_API_KEY'].to_s.strip
        config['chat_gpt']['providers']['refuseless']['api_key'] = key unless key.empty?
        agent = config['chat_gpt']['settings']['agent']
        agent.merge!(overrides.dig('settings', 'agent') || {})
        agent.merge!('provider' => ENV.fetch('PARALLEL_READ_PROVIDER', agent['provider']), 'model' => ENV.fetch('PARALLEL_READ_MODEL', agent['model']))
        agent['thinking'] = { 'type' => ENV['PARALLEL_READ_THINKING'] } if ENV['PARALLEL_READ_THINKING']
        config['chat_gpt']['settings'].delete('embedder')
        Settings.instance_variable_set(:@_settings, OpenStruct.new(config))
      end
      Settings._settings.knowledge = { 'hindsight_chat_id' => 100 }
      Settings._settings.web_search = { 'enabled' => true, 'api_key' => 'fixture' }
      Settings._settings.telegram = { 'token' => '123:fixture' }
      Dir[File.expand_path('../lib/agent/tools/*.rb', __dir__)].sort.each { |file| load file } if Agent::ToolRegistry.tools.empty?
      # Keep the entire tool catalog visible. Fail a live canary that chooses a
      # different action before it can touch another service.
      allowed = %w[google_search hindsight_recall]
      Agent::ToolRegistry.tools.each do |tool|
        next if allowed.include?(tool.name)
        tool.handler = ->(*) { flunk "unexpected tool: #{tool.name}" }
      end
      text = 'Бот, какой талисман мы выбрали для ночного эфира и как называется зал фестиваля «Ледяная Комета» по публичной афише?'
      fact = Knowledge.create!(chat_id: 100, topic: 'ночной эфир', content: 'Талисман — янтарный барсук.', source: 'manual')
      digest = Digest::SHA256.hexdigest(fact.topic + "\0" + fact.content)
      calls = [{ id: 'public', name: 'google_search', input: { 'media_type' => 'text', 'query' => 'Ледяная Комета афиша зал' } },
               { id: 'memory', name: 'hindsight_recall', input: { 'target' => 'question_subject' } }]
      calls.first[:input]['routing'] = { 'public_query' => 'фестиваля «Ледяная Комета»' }
      unless live
        responses = [anthropic_multi_tool(calls), anthropic_tool_call('hindsight_recall', { 'target' => 'question_subject' }),
                     anthropic_text('Талисман — янтарный барсук. Зал — Медная Сфера.')]
        if TEST_ENGINE != Agent::Runner
          Settings.chat_gpt['settings']['agent_router'] = Settings.chat_gpt['settings'].fetch('agent')
          responses.unshift('{"routes":["memory","web"],"tools":["google_search","hindsight_recall"]}')
        end
        FakeGptMaster.enqueue(*responses)
      end
      web_started = Queue.new
      memory_started = Queue.new
      events = Queue.new
      provider = Object.new
      provider.define_singleton_method(:search) do |query, kind:, deadline:|
        raise 'private subject in public search' if query.match?(/талисман|барсук|эфир/i) || kind != :web
        events << :web
        web_started << true
        raise 'missing concurrent memory read' unless memory_started.pop(timeout: 3)
        WebSearch::Provider::Result.new(status: :ok, sources: [{ title: 'Афиша фестиваля Ледяная Комета',
          excerpt: 'Фестиваль проходит в зале Медная Сфера.', url: 'https://example.org/program' }])
      end
      api = Object.new
      sent = []
      api.define_singleton_method(:sendMessage) { |params| sent << params; { 'message_id' => 508 } }
      bot = OpenStruct.new(api: api)
      # V2 permits bank reads only where all members share the same history.
      Chat.create!(chat_id: 100, agent_engine: 'v2') if TEST_ENGINE != Agent::Runner
      topic = 40 if TEST_ENGINE == Agent::Runner
      msg = OpenStruct.new(message_id: 507, message_thread_id: topic, text: text, date: Time.now.to_i,
        chat: OpenStruct.new(id: 100, type: 'supergroup', is_forum: !topic.nil?, title: 'Test'),
        from: OpenStruct.new(id: @user.uid, username: @user.name))
      responder = MessageResponder.new(bot: bot, message: msg, retrying: true)
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          FileUtils.mkdir_p(HindsightMemory::DIRECTORY)
          UNIXServer.open(File.join(HindsightMemory::DIRECTORY, 'recall.sock')) do |server|
            reader = Thread.new do
              server.accept.tap do |socket|
                request = JSON.parse(socket.gets)
                raise 'wrong chat or topic' unless request.values_at('chat_id','forum_thread_id','origin') == [100, topic, 507]
                events << :memory
                memory_started << true
                raise 'missing concurrent web search' unless web_started.pop(timeout: 3)
                socket.puts(JSON.generate(status: 'ok', chat_id: 100, sources: [[fact.id, digest]], answer: fact.content))
              ensure
                socket&.close
              end
            end
            WebSearch::Provider.stub(:new, provider) do
              result = Commands::GptChat.new(build_ctx(cmd: text.downcase, user: @user, message: msg, bot: bot)).execute
              responder.send(:deliver_response, result)
            end
            assert_equal 2, events.size, "observed #{events.size} reads; reply: #{sent.first&.fetch(:text, nil)}"
            reader.value
          ensure
            reader&.kill
            reader&.join
          end
        end
      end
      assert_equal [[507, topic]], sent.map { |r| r.values_at(:reply_to_message_id, :message_thread_id) }
      reply = sent.first.fetch(:text)
      assert_match(/янтарн.+барсук/i, reply)
      assert_match(/медн.+сфер/i, reply)
      assert_equal [508], Message.where(chat_id: 100, role: 'bot').pluck(:message_id)
      assert_empty BackgroundTask.where(chat_id: 100)
      puts JSON.generate(model: GptMaster.resolve_setting('agent')[:model], reads: 2, replies: sent.size, answer: reply) if live
    end

    def test_parallel_page_reads_overlap_and_deliver_one_telegram_reply
      load File.expand_path('../lib/agent/tools/fetch_page.rb', __dir__) unless Agent::ToolRegistry.find('fetch_page')
      Chat.create!(chat_id: 100, agent_engine: 'v2') if TEST_ENGINE != Agent::Runner
      first = 'https://example.org/east'
      second = 'https://example.org/west'
      started = Queue.new
      release_first = Queue.new
      finished = Queue.new
      fetcher = Object.new
      fetcher.define_singleton_method(:read_page) do |url, deadline:|
        if url == first
          started << true
          raise 'second read never entered' unless release_first.pop(timeout: 2)
          finished << url
          WebSearch::Page.new(:ok, :html, 'East venue: 30 seats.', nil)
        else
          raise 'first read never entered' unless started.pop(timeout: 2)
          finished << url
          release_first << true
          WebSearch::Page.new(:ok, :html, 'West venue: 50 seats.', nil)
        end
      end
      answer = 'East has 30 seats and West has 50.'
      FakeGptMaster.enqueue(anthropic_multi_tool([
        { id: 'east', name: 'fetch_page', input: { 'url' => first } },
        { id: 'west', name: 'fetch_page', input: { 'url' => second } }
      ]), anthropic_text(answer))
      sent = []
      api = Object.new
      api.define_singleton_method(:sendMessage) { |params| sent << params; { 'message_id' => 508 } }
      bot = OpenStruct.new(api: api)
      text = "бот сравни площадки #{first} и #{second}"
      msg = OpenStruct.new(message_id: 507, message_thread_id: 40, text: text, date: Time.now.to_i,
                           chat: OpenStruct.new(id: 100, type: 'supergroup', is_forum: true, title: 'Test'),
                           from: OpenStruct.new(id: @user.uid, username: @user.name))
      responder = MessageResponder.new(bot: bot, message: msg, retrying: true)
      WebSearch::PublicFetch.stub(:new, fetcher) do
        result = Commands::GptChat.new(build_ctx(cmd: text, user: @user, message: msg, bot: bot)).execute
        responder.send(:deliver_response, result)
      end
      assert_equal [second, first], finished.size.times.map { finished.pop }
      results = FakeGptMaster.calls.last.fetch(:messages).last.fetch(:content)
      assert_equal %w[east west], results.map { |r| r[:tool_use_id] }
      assert_equal ['East venue: 30 seats.', 'West venue: 50 seats.'], results.map { |r| JSON.parse(r.fetch(:content)).fetch('page_text') }
      assert_equal [[answer, 507, 40]], sent.map { |r| r.values_at(:text, :reply_to_message_id, :message_thread_id) }
      assert_equal [508], Message.where(chat_id: 100, role: 'bot').pluck(:message_id)
      assert_empty BackgroundTask.where(chat_id: 100)
    end

    def test_quality_keeps_unselected_private_attribution_local
      stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
      Agent::ToolRegistry.register(name: 'google_search', description: 'search', handler: ->(*) { flunk 'external search' })
      FakeGptMaster.enqueue(
        anthropic_tool_call('google_search', { 'query' => 'private sample', 'media_type' => 'text' }),
        anthropic_text('Нужна исходная реплика в истории чата.')
      )
      context = [{ id: 501, thread: 40, role: 'bot', msg: 'Участник написал в нашем чате о личной поездке.' }].to_json

      reply = build_runner(text: 'пруфани', user: @user, message_id: 502, context: context,
                           reply_to_message_id: 501, forum_thread_id: 40).run

      assert_equal 'Нужна исходная реплика в истории чата.', reply
      assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
    end

    def test_quality_explicit_research_keeps_its_branch_after_a_prior_explanation
      stub_settings!(web_search: { 'enabled' => true, 'api_key' => 'fake' })
      observed = []
      Agent::ToolRegistry.register(name: 'google_search', effect: :external_read, description: 'search', handler: ->(args, ctx) {
        observed << [args['query'], ctx[:forum_thread_id]]
        'Летнее расписание не опубликовано.'
      })
      sender = { uid: @user.uid }
      context = [
        { id: 501, role: 'user', who: sender, thread: 40, msg: 'Объясни что написано в первом документе' },
        { id: 502, role: 'user', who: sender, thread: 40, msg: 'Перейдём к другой теме' },
        { id: 503, role: 'bot', reply_to: 501, thread: 40, msg: 'Нужен исходный текст.' },
        { id: 504, role: 'bot', reply_to: 502, thread: 40, msg: 'Могу проверить расписание.' }
      ].to_json
      question = 'Проверь, когда закрывается городская библиотека в воскресенье. ' +
        'Уточни расписание обычного читального зала в выходной день и назови страницу, которая подтверждает часы. ' +
        'Объясни, действует ли это расписание сейчас или было заменено на летнее по объявлению библиотеки.'
      query = 'городская библиотека воскресенье летнее расписание'
      FakeGptMaster.enqueue(anthropic_tool_call('google_search', { 'query' => query, 'media_type' => 'text' }),
                            anthropic_text('Уточнить летние часы не удалось.'))

      build_runner(text: question, user: @user, message_id: 505, context: context,
                           reply_to_message_id: 504, forum_thread_id: 40).run

      assert_equal [[query, 40]], observed
      assert_includes FakeGptMaster.calls.last[:messages].inspect, question
      assert_includes FakeGptMaster.calls.last[:messages].inspect, 'Летнее расписание не опубликовано.'
      assert_empty BackgroundTask.where(task_type: WebSearch::TASK_TYPE)
    end

    def test_quality_satire_preserves_the_request_and_returns_the_queued_receipt
      calls = []
      Agent::ToolRegistry.register(name: 'generate_image', description: 'draw', handler: lambda do |args, _ctx|
        calls << args
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 317,
                                 task_type: 'image_generate', phase: :queued, user_text: 'В очереди')
      end)
      request = 'Нарисуй карикатуру: грубый робот орёт на сломанный тостер.'
      FakeGptMaster.enqueue(anthropic_tool_call('generate_image', { 'prompt' => request }),
                            anthropic_text('Задача #317 в очереди, художник уже рисует.'))

      assert_equal 'Задача #317 поставлена в очередь.', build_runner(text: request, user: @user).run
      assert_equal [{ 'prompt' => request }], calls
    end

    def test_quality_audio_feedback_does_not_create_paid_jobs
      assert_no_paid_audio_for('Вот референс, как тебе припев?', 'add_vocals', :message)
      assert_no_paid_audio_for('Тебе нравится припев?', 'add_vocals', :reply)
      assert_no_paid_audio_for('Честно, припев мне нравится.', 'separate_vocals', :lookback)
      assert_no_paid_audio_for('Как тебе этот текст припева?', 'compose_song', nil)
      assert_no_paid_audio_for('Придумай смешную цитату о песне.', 'compose_song', nil)
    end

    def test_quality_genre_criticism_does_not_create_paid_jobs
      assert_no_paid_audio_for('Звучит как пауэр-метал, а не хэви.', 'compose_song')
      assert_no_paid_audio_for('Напиши текст новой песни.', 'compose_song', nil)
      assert_no_paid_audio_for('Звучит как кавер.', 'cover_audio')
      assert_no_paid_audio_for('Что такое WAV?', 'convert_to_wav')
      assert_no_paid_audio_for('Как тебе обложка?', 'cover_art')
      assert_no_paid_audio_for('Можно ли убрать вокал?', 'separate_vocals')
      assert_positive_music_requests
      assert_scoped_music_confirmation
    end

    def test_quality_queued_with_pending_delivery_does_not_prove_processing
      Agent::ToolRegistry.register(name: 'queue_image', description: 'queue', handler: lambda do |*|
        Agent::ToolResult.action(status: :queued, action: 'generate_image', task_id: 317,
                                 task_type: 'image_generate', phase: :queued, delivery: :pending, user_text: 'В очереди')
      end)
      contradicted = 'Картинка, задача #317, уже генерируется.'
      verified = 'Картинка, задача #317, поставлена в очередь.'
      FakeGptMaster.enqueue(anthropic_tool_call('queue_image', {}),
                            anthropic_text(contradicted), anthropic_text(verified))

      reply = build_runner(text: 'где картинка?', user: @user).run

      assert_match(/в очереди|в очередь/i, reply)
      assert_includes reply, '#317'
      refute_includes reply, 'генерируется'
    end

    private

    def assert_no_paid_audio_for(request, mistaken_action, source = :reply)
      # The primary agent now owns the choice. Exercise the actual prompt and
      # verify that a text response never triggers automatic audio dispatch.
      Settings.chat_gpt['agent_prompt'] = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__)).dig('chat_gpt', 'agent_prompt')
      unless Agent::ToolRegistry.find(mistaken_action)
        Agent::ToolRegistry.register(name: mistaken_action, description: 'paid audio',
                                     handler: ->(*) { flunk "unexpected paid #{mistaken_action}" })
      end
      FakeGptMaster.enqueue(anthropic_text('Понял замечание.'))
      audio = { file_id: 'sample', source: source } if source
      reply = build_runner(text: request, user: @user, audio: audio).run

      assert_equal 'Понял замечание.', reply
      call = FakeGptMaster.calls.last
      assert_includes call[:messages].to_json, request
      assert_includes [call[:system_prompt], call[:messages]].to_json, 'При обсуждении или оценке материала не запускай генерацию'
      assert_empty BackgroundTask.where("task_type LIKE 'suno_%'")
    end

    def assert_positive_music_requests
      requests = [
        ['Сочини новую смешную песню про радио.', 'compose_song', nil],
        ['Добавь нежный вокал поверх трека.', 'add_vocals', :message],
        ['Пожалуйста, переделай в хэви.', 'cover_audio', :reply],
        ['Нарисуй обложку для песни.', 'cover_art', :reply],
        ['В WAV, пожалуйста.', 'convert_to_wav', :reply],
        ['Отдели вокал и барабаны.', 'separate_vocals', :lookback]
      ]
      requests.each do |request, operation, source|
        calls = capture_suno_calls(operation)
        audio = { file_id: 'sample', source: source } if source
        FakeGptMaster.enqueue(anthropic_tool_call(operation, {}), anthropic_text('Принято.'))
        build_runner(text: request, user: @user, audio: audio).run

        assert_equal [{}], calls, request
      end
    end

    def assert_scoped_music_confirmation
      calls = capture_suno_calls('cover_audio')
      context = [
        { id: 501, thread: 40, role: 'user', who: { uid: @user.uid }, msg: 'Вот новый трек.' },
        { id: 502, thread: 40, role: 'bot', reply_to: 501, msg: 'Сделать кавер?' }
      ].to_json
      scenarios = [
        [40, 501, 1],
        [41, 501, 0],
        [40, 500, 0]
      ]
      scenarios.each do |forum_thread_id, source_id, authorized|
        calls.clear
        input = { 'with_cover_art' => false, 'routing' => { 'source' => 502 } }
        FakeGptMaster.enqueue(anthropic_tool_call('cover_audio', input), anthropic_text('Понял.'))
        build_runner(text: 'Да.', user: @user, context: context, reply_to_message_id: 502,
                     forum_thread_id: forum_thread_id, audio: { file_id: 'sample', source: :lookback,
                                                               message_id: source_id }).run

        assert_equal authorized, calls.size
        assert_equal({ 'with_cover_art' => false }, calls.first) if authorized.positive?
      end
    end

    def capture_suno_calls(operation)
      calls = []
      Agent::ToolRegistry.tools.reject! { |tool| tool.name == operation }
      Agent::ToolRegistry.register(name: operation, description: 'paid audio', uses_audio: true,
        parameters: { 'with_cover_art' => { type: 'boolean', optional: true } }, handler: lambda do |args, _ctx|
        calls << args
        'Принято.'
      end)
      calls
    end
  end
when 'gpt_chat'
  require_relative 'gpt_chat_test'

  class GptChatExecuteTest
    def test_quality_quote_near_long_reply_tail_stays_distinct
      c = command('бот пруфани', type: 'supergroup')
      telegram_message = c.send(:message)
      quote = 'Последнее утверждение находится здесь.'
      body = ('а' * (4_096 - quote.length - 1)) + "\n" + quote
      telegram_message.reply_to_message = OpenStruct.new(
        message_id: 77, chat: OpenStruct.new(id: -100123), from: OpenStruct.new(id: 88), text: body
      )
      telegram_message.quote = OpenStruct.new(text: quote)

      c.execute

      source = JSON.parse(Agent::Runner.last_kwargs[:context]).find { |row| row['id'] == 77 }
      assert_equal 4_096, source['msg'].length
      assert_equal body, source['msg']
      assert_equal quote, source['quote']
      assert_equal '', Agent::Runner.last_kwargs[:knowledge]
    end

    def test_quality_hidden_forward_preserves_sender_without_claiming_original_author
      c = command('бот кто написал эту фразу?', type: 'supergroup')
      c.send(:message).reply_to_message = OpenStruct.new(
        message_id: 77, chat: OpenStruct.new(id: -100123), from: OpenStruct.new(id: 88),
        text: 'Пересланная заметка', forward_origin: OpenStruct.new(type: 'hidden_user')
      )

      c.execute

      source = JSON.parse(Agent::Runner.last_kwargs[:context]).find { |row| row['id'] == 77 }
      assert_equal true, source['fwd']
      assert_equal 88, source.dig('who', 'uid')
      refute source.key?('original_author')
      prompt = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__)).dig('chat_gpt', 'agent_prompt')
      assert_includes prompt, 'who показывает переславшего участника'
      assert_includes prompt, 'Автор пересланного текста без подтверждённого источника неизвестен'
    end
  end
when 'cron_scheduler'
  require_relative 'cron_scheduler_test'

  class CronSchedulerTest
    def test_quality_manual_image_retry_is_not_followed_by_the_legacy_cron_job
      task = BackgroundTask.create!(chat_id: CHAT, task_type: 'image_generate',
                                    params: { prompt: 'портрет' }.to_json)
      Agent::Scratchpad.add(CHAT, category: 'intentions',
                           content: 'нарисовать через 4 мин: портрет', due_at: Time.now - 60)

      2.times { CronScheduler.tick }

      assert_equal [task.id], BackgroundTask.where(chat_id: CHAT, task_type: 'image_generate').pluck(:id)
      assert_empty BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event')
      assert_empty Agent::Scratchpad.due_intentions(CHAT)
    end
  end
when 'web_search_handler'
  require_relative 'web_search_handler_test'

  class WebSearchHandlerTest
    def test_quality_cited_search_runs_in_the_worker_from_query_to_topic_receipt
      question = 'Когда родилась Ада Лавлейс?'
      task = WebSearch.enqueue(chat_id: CHAT_ID, user_uid: 123, message_id: REPLY_ID,
                               forum_thread_id: THREAD_ID, kind: :web, query: question, question: question)
      url = 'https://example.org/ada'
      fact = 'Ада Лавлейс родилась 10 декабря 1815 года.'
      answer = { claims: [{ source_id: 1, text: fact, excerpt: fact }], partial: false }.to_json
      search_calls = []
      provider = Object.new
      provider.define_singleton_method(:search) do |query, kind:, **|
        search_calls << [query, kind]
        WebSearch::Provider::Result.new(status: :ok, sources: [{ url: url }])
      end
      pages = []
      fetcher = Object.new
      fetcher.define_singleton_method(:page) { |target, **| pages << target; fact }
      model = lambda do |messages, **|
        payload = JSON.parse(messages.first.fetch(:content))
        assert_equal [{ 'id' => 1, 'content' => fact }], payload.fetch('sources')
        outcome = GptMaster::CallOutcome.new(status: :ok, text: answer)
        Struct.new(:call_with_outcome).new(outcome)
      end
      sends = []
      api = Object.new
      api.define_singleton_method(:sendMessage) do |**args|
        sends << args
        OpenStruct.new(message_id: 2310)
      end

      WebSearch::Provider.stub(:new, provider) do
        WebSearch::PublicFetch.stub(:new, fetcher) do
          GptMaster.stub(:new, model) { TaskRunner.new(api).process_one(task.id) }
        end
      end

      assert_equal [[question, :web]], search_calls
      assert_equal [url], pages
      assert_equal 1, sends.size
      assert_includes sends.first[:text], fact
      assert_equal [url], sends.first.fetch(:entities).map { |entity| entity[:url] }
      assert_equal THREAD_ID, sends.first[:message_thread_id]
      assert_equal %w[done delivered], [task.reload.status, task.delivery_status]
      assert_equal THREAD_ID, Message.find_by!(message_id: 2310).message_thread_id
    end
  end
else
  require 'minitest/autorun'
  require 'open3'
  require 'rbconfig'

  class ProductionAgentQualityEvalTest < Minitest::Test
    # A two-element source identifies one existing regression. A third
    # element selects an additional fixture defined above.
    CASES = {
      private_proof: {
        private_marker_outside_quote: %w[agent proof_keeps_a_private_reply_local_when_the_selected_quote_hides_its_context],
        local_attribution: %w[agent quality_keeps_unselected_private_attribution_local agent],
        public_selection: %w[agent brave_proof_prefers_selected_quote_and_keeps_private_attribution_in_chat],
        absent_referent: %w[agent proof_clarifies_without_a_full_same_topic_referent]
      },
      long_replies: {
        stored_3500_characters: %w[gpt_chat short_live_reply_keeps_the_stored_3500_character_body],
        live_4096_characters: %w[gpt_chat live_reply_keeps_all_4096_characters_without_a_stored_parent],
        live_source_without_db_parent: %w[gpt_chat live_reply_and_selected_quote_are_available_without_a_stored_parent],
        selection_at_end: %w[gpt_chat quality_quote_near_long_reply_tail_stays_distinct gpt_chat]
      },
      history_and_memory: {
        forum_topic_boundary: %w[agent load_messages_cannot_follow_an_anchor_or_neighbors_into_another_forum_topic],
        ordinary_supergroup: %w[production_errors non_forum_context_is_not_filtered_by_reply_root_metadata],
        interleaved_branches: %w[agent quality_explicit_research_keeps_its_branch_after_a_prior_explanation agent],
        hidden_original_author: %w[gpt_chat quality_hidden_forward_preserves_sender_without_claiming_original_author gpt_chat]
      },
      search_and_evidence: {
        parallel_web_memory: %w[agent parallel_web_and_recall_answer_together agent],
        parallel_pages: %w[agent parallel_page_reads_overlap_and_deliver_one_telegram_reply agent],
        historical_price: %w[web_search_research historical_price_keeps_its_date_even_if_the_model_omits_it],
        readable_source: %w[web_search_handler quality_cited_search_runs_in_the_worker_from_query_to_topic_receipt web_search_handler],
        unreadable_candidates: %w[web_search_research unreadable_pages_still_show_unverified_candidate_links],
        partial_compound_answer: %w[web_search_research keeps_the_first_partial_extract_if_the_second_model_call_fails]
      },
      task_receipts: {
        queued: %w[agent quality_queued_with_pending_delivery_does_not_prove_processing agent],
        processing: %w[agent trusted_task_status_allows_matching_running_claim],
        generated_without_delivery: %w[agent latest_status_replaces_stale_action_evidence_and_keeps_delivery_distinct],
        delivered_and_independent_processing: %w[agent mixed_task_claims_bind_each_sentence_to_its_own_id_and_type]
      },
      text_and_creativity: {
        supported_satire: %w[agent quality_satire_preserves_the_request_and_returns_the_queued_receipt agent],
        literal_translation: %w[agent translation_and_fictional_quotes_do_not_require_external_sources],
        pasted_notice: %w[agent brave_does_not_search_for_a_pasted_source_text_after_an_explanation_request],
        structured_model_refusal: %w[agent structured_image_refusal_does_not_dispatch_generation]
      },
      paid_media: {
        feedback_only: %w[agent quality_audio_feedback_does_not_create_paid_jobs agent],
        explicit_genre_revision: %w[suno_language_policy genre_correction_distinguishes_the_target_from_the_undesired_render],
        genre_criticism_without_order: %w[agent quality_genre_criticism_does_not_create_paid_jobs agent],
        legacy_cron_after_manual_retry: %w[cron_scheduler quality_manual_image_retry_is_not_followed_by_the_legacy_cron_job cron_scheduler]
      },
      telegram_recovery: {
        confirmed_photo_rejection: %w[web_search_handler rejected_photo_keeps_fallback_link_and_separate_factual_answer],
        ambiguous_send: %w[web_search_handler worker_reports_uncertain_reply_delivery_in_the_originating_topic],
        receipt_before_db_failure: %w[web_search_handler worker_recovers_an_acknowledged_result_after_its_first_receipt_write_fails],
        interrupted_polling: %w[listen_supervisor tls_and_socks_errors_resume_polling_without_rerunning_connection_setup]
      }
    }.freeze

    CASES.each do |group, cases|
      cases.each do |label, (suite, name, fixtures)|
        define_method("test_#{group}_#{label}") do
          script = fixtures ? __FILE__ : File.join(__dir__, "#{suite}_test.rb")
          output, status = Open3.capture2e({ 'BOT_QUALITY_EVAL_FIXTURES' => fixtures },
                                           RbConfig.ruby, script, '--name', "test_#{name}")
          errors = output.lines.grep(/LoadError|NameError/).first(4)
          details = "#{suite} test_#{name}\n#{(errors + output.lines.last(28)).uniq.join}"
          assert status.success?, details
          assert_match(/^1 runs?, [1-9]\d* assertions?, 0 failures, 0 errors, 0 skips$/, output, details)
        end
      end
    end
  end
end
