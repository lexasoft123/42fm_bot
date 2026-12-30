require_relative '../hindsight_memory'
require 'erb'
require 'timeout'
require 'uri'
require 'set'
require 'digest'
require_relative 'scratchpad'
require_relative 'parallel_reads'
require_relative 'read_dependencies'
require_relative 'tool_result'
require_relative 'error_reporter'
require_relative '../image_gen/catalog'
require_relative '../web_search'
require_relative '../web_search/public_fetch'
require_relative '../chat_context'
require_relative '../chat_context/local_lookup'
require_relative 'tool_routing'
require_relative 'song_revision'

module Agent
  # Each engine owns its loop. A turn owns the shared request data, domain
  # operations, evidence and delivery lifecycle for exactly one invocation.
  class Turn
    OPTIONAL_REVIEW_SECONDS = 3
    STATISTIC_SOURCE_SECONDS = 5
    STATISTIC_SOURCE_LIMIT = 3
    STATISTIC_REPLY = 'Дай один показатель из прочитанного источника. Если число установлено, скопируй из источника точное число с напечатанной единицей и масштабом. Верни только JSON {"value":"дословное число с единицей из страницы", "source":"точный открытый URL"}. Не добавляй сравнения или другие цифры. Если данных пока нет, уточни поиск или скажи, что ответа нет.'.freeze
    DEFERRED_STATISTIC_SEARCH = 'Сначала проверь результаты первого запроса. Используй другой поисковый запрос, только если они не отвечают на вопрос.'.freeze
    IMAGE_ANSWER_RECOVERY_SECONDS = 15
    IMAGE_REFERENCE_MISSING = 'Не удалось получить нужные референсы. Изображение не запущено.'.freeze
    IMAGE_MODE_ERROR = 'Не удалось определить, как использовать исходное изображение. Задача не запущена.'.freeze
    MAX_ITERATIONS = 5
    MAX_FACT_SEARCH_ROUNDS = 2
    MAX_HISTORY_RESULT_LENGTH = 16_000
    MAX_TOOL_RESULT_LENGTH = 2000
    # Per-iteration latency above this threshold gets a WARN-level log so
    # slow API calls show up in `grep WARN log/bot.log` without having to
    # parse every iteration line. Pile-up of slow iterations is what
    # backs up `bot.listen`'s single-threaded queue.
    SLOW_ITERATION_MS = 5_000
    # finish/stop reasons meaning the output budget ran out (reasoning counts
    # toward it on DeepSeek) — retrying the same context would just repeat it.
    OUTPUT_BUDGET_STOPS = %w[length max_tokens].freeze
    EMPTY_REPLY_NUDGE = 'Ответ на запрос пользователя не дошёл — текста не было. Ответь сейчас: ' \
                        'если нужен инструмент, вызови его; иначе дай текстовый ответ по-русски.'.freeze
    SAFE_FAILURE_REPLY = 'Не смог нормально оформить ответ — попробуй ещё раз.'.freeze
    UNKNOWN_STATUS_REPLY = 'Не могу подтвердить текущий статус задачи.'.freeze
    PHOTO_MEDIA_TERM = /(?<![[:alpha:]])(?:фотографи(?:я|ю|и|й|ям|ями|ях)|фото|фотк(?:а|и|у|е|ой|ам|ами|ах)|картинк(?:а|и|у|е|ой|ам|ами|ах)|картинок|изображени(?:е|я|ю|ем|и|й|ями|ям|ях)|photos?|images?|pictures?)(?![[:alpha:]])/i
    PHOTO_LOOKUP_PREFIX = /\A\s*(?:(?:пожалуйста|please),?\s+)?(?:найди|поищи|погугли|ищи|find|search|google|фото|photos?)(?![[:alpha:]])/i
    PHOTO_FACT_QUESTION = /(?:кто|когда|где|сколько|почему|в\s+како[йем]|who|when|where|how)(?![[:alpha:]])/i
    PHOTO_FACT_PROMPT = /(?:(?:рас?скажи|скажи|ответь|tell\s+me)\s+)?#{PHOTO_FACT_QUESTION}/i
    SUBJECT_PRONOUN = /(?<![[:alnum:]])(?:он|она|они|его|ее|её|их|ему|ей|им|he|she|they|him|her|his|their)(?![[:alnum:]])/i
    BIRTH_DATE_QUESTION = /(?:когда.{0,80}\sродил(?:ся|ась|ись)|дата\s+рождения|when.{0,80}\bborn\b|date of birth)/i
    EXPLICIT_WEB_SEARCH = /(?<![[:alpha:]])(?:погугли|загугли|(?:найди|поищи)\s+в\s+интернете|google|search\s+the\s+web|look\s+up\s+online)(?![[:alpha:]])/i
    PROOF_FOLLOWUP = ChatContext::PROOF_FOLLOWUP
    PRIVATE_PROOF_SUBJECT = /
      \b(?:our\ chat|this\ chat|chat\ history|in\ this\ thread|private\ chat|direct\ messages?)\b
      |(?:в|из)\s+(?:(?:этом|этого|нашем|нашего)\s+)?(?:чат[еау]|тред[еау]|тем[еыу]|личк[еиу])
      |переписк|(?:личн|частн)[[:alpha:]]*\s+сообщени
      |(?:написал[аи]?|сказал[аи]?|прислал[аи]?)\s+мне
      |\bmy\s+(?:address|phone|passcode|password|door\s+code|passport)\b
      |(?:мой|моя|мо[ие]|наш|наша|наши)\s+(?:адрес|телефон|домофон|паспорт|парол[ья]|код)
      |код\s+домофона|домофон[[:alpha:]]*[:\s]+\d+|tg:\/\/user|(?<!\S)@[[:alnum:]_]+
    /ix
    PUBLIC_PROOF_AUTHORITY = /(?:NASA|НАСА|NOAA|ESA|CDC|ВОЗ|WHO|ООН|UNICEF|Росстат[ауе]?|Reuters|Рейтер|BBC|Би-би-си)/i
    PUBLIC_PROOF_ATTRIBUTION = /\A(?:\b(?:according to|from)\s+#{PUBLIC_PROOF_AUTHORITY}\b|(?:по\s+(?:данным|информации|сообщению)|согласно)\s+#{PUBLIC_PROOF_AUTHORITY}(?![[:alpha:]])|#{PUBLIC_PROOF_AUTHORITY}\s+(?:сообща[ею]т|сообщил[аи]?|подтверждает|reports|reported|confirms|said)(?![[:alpha:]]))[\s,:—–]+(?:(?:что|that)\s+)?/i
    PUBLIC_PROOF_HOST = /(?:\A|\.)(?:gov|gov\.uk|gov\.ru|esa\.int|who\.int|un\.org|unicef\.org|reuters\.com|bbc\.(?:com|co\.uk)|apnews\.com|wikipedia\.org|britannica\.com)\z/i
    PROOF_CLARIFICATION = 'Уточни, какое утверждение или тему проверить.'.freeze
    EXPLICIT_RESEARCH = /\A\s*(?:(?:пожалуйста|please),?\s+)?(?:#{EXPLICIT_WEB_SEARCH}|(?:найди|поищи)\s+(?:источники|статью|публикации|доказательства|ссылки|цитату|фразу)|найди\s+подтверждение|(?:исследуй|изучи|проверь)\s+в\s+интернете|research\s+online|(?:пруфани|подтверди)(?=(?:[,:]|\s+)\s*\S))(?![[:alpha:]])/i
    FACT_LOOKUP_PREFIX = /\A\s*(?:(?:пожалуйста|please),?\s+)?(?:поищи|найди|проверь|find|look\s+up|search\s+for)(?:\s+|[,:]\s*)\S/i
    LOCAL_LOOKUP_SUBJECT = /(?:радио|эфир|трек|песн[ияю]|музык|заказ|очеред|задач|radio|track|song|queue|task)/i
    CURRENT_PRICE_TERM = /(?<![[:alpha:]])(?:цен[аыуе]|стоимост[ьи]|себестоимост[ьи]|курс[ае]?|акци[яий]|валют[аы]|финанс[ыа]?|stocks?|prices?|costs?|break[- ]?even|exchange\s+rate)(?![[:alpha:]])/i
    CURRENT_TIME_TERM = /(?<![[:alpha:]])(?:сейчас|сегодня|текущ[[:alpha:]]+|актуальн[[:alpha:]]+|current(?:ly)?|today|now)(?![[:alpha:]])/i
    SEARCH_CREATIVE_OUTPUT = /(?:стих[[:alpha:]]*|рассказ[[:alpha:]]*|шутк[[:alpha:]]*|картинк[[:alpha:]]*|изображени[[:alpha:]]*|песн[[:alpha:]]*|трек[[:alpha:]]*|видео|poem|story|joke|image|picture|song|track|video)/i
    SEARCH_FOLLOWUP_ACTION = /(?:поставь|включи|закажи|удали|отмени|нарисуй|сочини|play|queue|remove|cancel|draw|(?:напиши|создай|сгенерируй|сделай|write|create|generate|make)(?=[^.!?;]{0,80}#{SEARCH_CREATIVE_OUTPUT}))(?![[:alpha:]])/i
    IMAGE_TEXT_REQUEST = /(?<![[:alpha:]])(?:скажи|расскажи|объясни|поясни|ответь|напиши|опиши|назови|сочини|переведи|проанализируй|разбери|оцени|анализ|аналитику|tell|explain|answer|write|describe|translate|analy[sz]e|analysis|evaluate)(?![[:alpha:]])/i
    INTEGRITY_NUDGE = 'Предыдущий текст содержит внутренний синтаксис агента или вызова инструмента. ' \
                      'Перепиши только пользовательский ответ обычным русским текстом. Не показывай ' \
                      'рассуждения, JSON, имена функций, служебные поля и не вызывай инструменты. ' \
                      'Не утверждай статус очереди, генерации или доставки, если он не подтверждён ' \
                      'результатом уже выполненного инструмента.'.freeze

    def initialize(text:, context:, knowledge:, radio:, chat_id:, user:, requester_uid: nil, api: nil, image: nil, visual_preview: nil, phrase: nil, audio: nil, reply_to_message_id: nil, message_id: nil, photo_source_present: false, photo_source_message_id: nil, original_request_text: nil, memory_question: nil, user_initiated: true, forum_thread_id: nil, forum_chat: false, private_chat: false, tools_enabled: true, excluded_tools: [], persist_deferred_intents: true, report_errors: true, local_chat_lookup: false, public_nickname_search: nil, progress: nil, video_references: {}, telegram_job_status: nil)
      @progress = progress if user_initiated
      @text       = text
      @context    = context
      @knowledge  = knowledge
      @local_chat_lookup = local_chat_lookup
      @history_photo_request = user_initiated && ChatContext::LocalLookup.photo_history_request?(text)
      @history_video_request = user_initiated && ChatContext::LocalLookup.video_history_request?(text)
      @public_nickname_search = public_nickname_search
      @photo_source_present = photo_source_present || !image.nil?
      @image      = image if image.is_a?(Hash) && image[:data].to_s != ''
      @visual_preview = visual_preview if !@image && visual_preview.is_a?(Hash) && !visual_preview[:data].to_s.empty?
      @phrase     = phrase
      @audio      = audio
      @radio      = radio
      @chat_id    = chat_id
      @user       = user
      @message_id = message_id
      # True only for real user turns (gpt_chat/gpt_question). The agent-event
      # loop uses a synthetic prompt that echoes the original
      # request, so the draw-directive watchdog must stay OFF there — otherwise
      # it would re-trigger image-gen on the very loop built to prevent that.
      @user_initiated = user_initiated
      @requester_uid = requester_uid
      @tools_enabled = tools_enabled
      @fact_search_rounds = 0
      @image_mode_errors = 0
      @excluded_tools = Array(excluded_tools).map(&:to_s)
      prose = status_request_prose(text)
      @direct_answer_requested = user_initiated && prose.match?(/(?:без (?:веб[- ]?)?поиска|не (?:гугли|ищи в интернете)|(?:сам(?:а)? (?:отвечай|ответь)|(?:отвечай|ответь) сам(?:а)?)(?=[.!?,\s]|\z)|without (?:web )?search|don.t search the web)/i)
      @excluded_tools |= %w[google_search fetch_page] if @direct_answer_requested
      @excluded_tools.freeze
      @persist_deferred_intents = persist_deferred_intents
      @report_errors = report_errors
      # Only payloads produced by ToolResult.action inside this turn are
      # authoritative. Provider-written JSON must never manufacture state.
      @trusted_action_payloads = {}
      @latest_evidence = {}
      @latest_evidence_batch = []
      @evidence_sequence = 0
      # When the user attached/replied with an image, route through `agent_vision`
      # (typically Anthropic with vision) so the model can actually see it. The
      # text-only `agent` setting (typically DeepSeek for cheaper tool-loop runs)
      # doesn't accept image content blocks. Falls back to `agent` if the chosen
      # setting isn't configured — preserves backward compat for envs / tests
      # that haven't defined an `agent_vision` setting.
      @setting   = pick_setting
      @api_type  = GptMaster.resolve_setting(@setting)[:api_type]
      @vision_image = @setting == 'agent_vision' ? (@image || @visual_preview) : nil
      @pixels_available = !@vision_image.nil?
      @explicit_photo_ids = explicit_photo_message_ids
      @current_photo_required = referenced_attached_photo?
      @expected_photo_ids = @explicit_photo_ids.dup
      @expected_photo_ids << photo_source_message_id if photo_source_message_id && (@explicit_photo_ids.empty? || @current_photo_required)
      @expected_photo_ids.uniq!
      @pixel_source_ids = []
      @pixel_source_ids << photo_source_message_id if @vision_image && photo_source_message_id
      # Images fetched mid-loop by tools (view_image) — queued here by
      # materialize_result, injected into `messages` after the iteration's
      # tool results, then the setting upgrades to agent_vision.
      @pending_images = []
      @pending_image_source_ids = []
      @pages_attempted = Set.new
      @parallel_evidence = {}
      @inline_recall_results = []
      @fact_lookup_refs = {}
      @search_result_urls = []
      @search_queries_by_url = {}
      @opened_search_pages = {}
      @media_search_results = {}
      @search_image_references = {}
      @pending_image_references = Set.new
      @resolved_image_references = Set.new
      @text_search_queries = []
      @text_search_evidence = false
      @text_search_covered = []
      @text_search_sources = []
      @read_dependencies = ReadDependencies.new
      @batch_read_kinds = Set.new
      @action_prerequisites = {}
      @action_deliverables = {}
      @pending_prerequisites = {}
      @dependent_action_receipts = {}
      @video_results = {}
      @video_output_labels = {}
      @loaded_quote_rows = []
      @search_fallback_links = []
      @weather_city_coverage = Hash.new { |hash, key| hash[key] = [] }
      @image_call_cache = {}
      @compound_image_receipts = []
      @route_rejected = false
      @photo_clarification = false
      @photo_subject_matched = false
      @search_nudged = false
      LOGGER.warn "[chat=#{chat_id}] #{self.class} initialized without Telegram api — tools that send media will fail" unless api
      @tool_ctx  = { radio: radio, chat_id: chat_id, user: user, api: api, video_references: video_references,
                     image: image, audio: audio,
                     audio_source: audio && audio[:source],
                     # Tools that pick an IMPLIED source (no reply/attachment)
                     # must not do so on synthetic agent_event/cron turns, and
                     # must stay inside the forum topic the request came from.
                     user_initiated: user_initiated,
                     forum_thread_id: forum_thread_id, forum_chat: forum_chat,
                     # For PendingAudioRequest: replay this request when the
                     # user's next DM message is the missing audio file.
                     private_chat: private_chat,
                     request_text: text,
                     original_request_text: original_request_text || text,
                     memory_question: memory_question,
                     image_prompt_context: context,
                     image_prompt_knowledge: knowledge,
                     record_text_search: method(:record_search_discovery),
                     record_page: method(:record_page),
                     record_search_fallback_links: ->(links) { @search_fallback_links |= links },
                     message_id: message_id,
                     reply_to_message_id: reply_to_message_id,
                     photo_source_present: @photo_source_present,
                     photo_source_message_id: photo_source_message_id,
                     can_view_image: can_view_image? }
      if telegram_job_status && user_initiated && message_id.to_i.positive?
        @tool_ctx[:telegram_job_status] = -> { prepare_telegram_job_status(telegram_job_status[:thread_id]) }
      end
    end

    def pick_setting
      return 'agent' unless @image || @visual_preview
      has_vision = Settings.chat_gpt&.dig('settings')&.key?('agent_vision')
      has_vision ? 'agent_vision' : 'agent'
    end

    # Whether the view_image tool can actually get an image in front of the
    # model this turn. True when we're already on agent_vision, or when
    # agent_vision exists AND shares api_type with the active setting — the
    # mid-loop switch replays accumulated assistant/tool messages, which are
    # provider-shaped; switching across api_types (anthropic ↔ openai)
    # would corrupt the request, so the tool degrades gracefully instead.
    def can_view_image?
      return true if @setting == 'agent_vision'
      return false unless Settings.chat_gpt&.dig('settings')&.key?('agent_vision')
      GptMaster.resolve_setting('agent_vision')[:api_type] == @api_type
    rescue => e
      LOGGER.warn "[chat=#{@chat_id}] [AGENT] can_view_image?: #{e.class}: #{e.message}" if defined?(LOGGER)
      false
    end

    attr_reader :last_turn_metrics, :deferred_recall_receipt

    def telegram_answer(reply)
      return reply unless @shared_job_status

      jobs = @shared_job_status.jobs.pluck(:id)
      return reply if jobs.empty?
      return '' if reply.to_s.strip.casecmp?('(skip)')

      receipts = @trusted_action_payloads.keys.filter_map do |json|
        action = JSON.parse(json)
        action['message'] if action['status'] == 'queued' && jobs.include?(action['task_id'])
      end
      receipts += jobs.map { |id| "Задача ##{id} поставлена в очередь." }
      answer = reply.to_s
      receipts.uniq.each { |receipt| answer = answer.gsub(receipt, '') }
      answer.gsub(/.+?(?:[.!?]+(?=\s|\z)|(?=\n|\z))/) do |sentence|
        shared_receipt = sentence.match(/\A(.+)[,;]\s*(?:а|и|но)\s+([^,;]+)\z/i)
        if shared_receipt && queued_job_acknowledgement?(shared_receipt[2], jobs)
          shared_receipt[1].rstrip + sentence[/[.!?]+\z/].to_s
        elsif queued_job_acknowledgement?(sentence, jobs)
          ''
        else
          sentence
        end
      end.strip.gsub(/\n{3,}/, "\n\n")
    end

    def run
      @deferred_recall_receipt = nil
      reset_turn_metrics
      @progress.open_corrections if @progress.respond_to?(:open_corrections)
      result = catch(:telegram_answer_corrected) { run_inner }
      result = finish_turn_corrections(result)
      if @answering_correction
        result = discard_stale_recall(result)
        @turn_status = classify_turn_status(result)
        return with_search_fallback_links(result)
      end
      if @last_status_display && !status_only_request? && !result.to_s.empty?
        status = sanitize_telegram_identity_links(@last_status_display)
        result = "#{status}\n#{result}" unless result.include?(status)
      end
      image_pending = @pending_prerequisites.keys.any? { |key| key.first == 'generate_image' }
      reference_pending = @pending_image_references.any? ||
        (compound_photo_search_edit? && @resolved_image_references.empty? && @compound_image_receipts.empty? && !@image_failure_notice)
      if compound_image_reply?
        notice = if @compound_image_receipts.any?
          @compound_image_receipts.join("\n")
        elsif reference_pending
          IMAGE_REFERENCE_MISSING
        elsif image_pending
          'Для иллюстрации нужны подтверждённые данные. Задача не запущена.'
        else
          @image_failure_notice || (@last_action_tool == 'generate_image' && deterministic_action_fallback) || 'Иллюстрация не запущена.'
        end
        if (result == notice || result == SAFE_FAILURE_REPLY || result.blank?) && @compound_image_draft &&
           (!factual_search_required? || search_evidence_complete?(draft: @compound_image_draft))
          result = @compound_image_draft
        end
        notices = @compound_image_receipts.presence || [notice]
        result = notices.reduce(result) { |reply, message| join_image_reply(reply, message) }
      end
      result = join_image_reply(result, IMAGE_REFERENCE_MISSING) if reference_pending
      if @pending_prerequisites.any? && !(compound_image_reply? && image_pending && @compound_image_receipts.empty? &&
                                         @pending_prerequisites.keys.all? { |key| key.first == 'generate_image' })
        result = join_image_reply(result, deterministic_action_fallback(include_unverified: false))
        result = join_image_reply(result, ReadDependencies::UNAVAILABLE)
      end
      @turn_status = classify_turn_status(result)
      if @public_nickname_search && !public_nickname_web?
        result = [result, 'Для поиска фото в интернете укажи публичное имя или пришли ссылку.'].join("\n\n")
      end
      with_search_fallback_links(discard_stale_recall(result))
    rescue GptMaster::RefusalError
      @turn_status = 'provider_refusal'
      reply = deterministic_status_fallback || deterministic_action_fallback || (@user_initiated ? 'Провайдер модели отклонил запрос.' : '')
      with_search_fallback_links(reply)
    rescue GptMaster::BalanceError
      @turn_status = 'provider_balance_error'
      result = deterministic_status_fallback || deterministic_action_fallback ||
        (@user_initiated ? 'Не могу ответить: у провайдера модели закончился баланс.' : '')
      with_search_fallback_links(result)
    rescue => e
      @turn_status = 'exception'
      raise
    ensure
      trace_fact_use(result) if @fact_search_rounds.positive? || @fact_lookup_refs.any?
      emit_turn_metrics
    end
  end
end

require_relative 'turn/context'
require_relative 'turn/provider'
require_relative 'turn/delivery'
require_relative 'turn/parallel'
require_relative 'turn/tool_execution'
require_relative 'turn/tool_results'
require_relative 'turn/vision'
require_relative 'turn/finalization'
require_relative 'turn/search'
require_relative 'turn/citation'
require_relative 'turn/research'
require_relative 'turn/metrics'
require_relative 'turn/integrity'
require_relative 'turn/evidence'
require_relative 'turn/requests'
require_relative 'turn/preparation'
require_relative 'turn/draft_review'
require_relative 'turn/batches'
