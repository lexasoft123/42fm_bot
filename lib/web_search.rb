module WebSearch
  MAX_IMAGE_REFERENCES = 4
  MAX_IMAGE_REFERENCE_SECONDS = 12
  PAGE_UNAVAILABLE = 'Не удалось прочитать страницу по указанной ссылке.'.freeze
  TASK_TYPE = 'web_search'.freeze
  KINDS = %i[web photo gif].freeze
  MAX_PENDING_PER_CHAT = 2
  MAX_PENDING = 12
  MAX_QUERY_LENGTH = 600
  DEFAULT_ANSWER_TIMEOUT_SECONDS = 5.0
  MAX_ANSWER_TIMEOUT_SECONDS = 12.0

  def self.enabled?
    settings['enabled'] == true && !api_key.empty?
  end

  def self.api_key
    settings['api_key'].to_s.strip
  end

  def self.cloudflare
    settings['cloudflare']
  end

  def self.answer_timeout_seconds
    seconds = Float(settings['answer_timeout_seconds'], exception: false)
    return DEFAULT_ANSWER_TIMEOUT_SECONDS unless seconds&.finite?

    seconds.clamp(DEFAULT_ANSWER_TIMEOUT_SECONDS, MAX_ANSWER_TIMEOUT_SECONDS)
  end

  def self.settings
    config = Settings.web_search if Settings.respond_to?(:web_search)
    config.is_a?(Hash) ? config : {}
  end
  private_class_method :settings

  def self.enqueue(chat_id:, user_uid:, message_id:, forum_thread_id:, query:, kind:,
                   question:, web_query: nil, web_question: nil, reply_to_message_id: nil, forum_chat: false)
    return unless enabled? && KINDS.include?(kind) && query.is_a?(String) && query.strip.present?

    scope = BackgroundTask.where(task_type: TASK_TYPE)
    origin = "web_search:#{chat_id}:#{message_id}" if message_id.is_a?(Integer) && message_id.positive?
    if origin && (existing = scope.find_by(external_id: origin))
      return existing if existing.status == 'pending'
      return
    end
    pending = scope.pending
    return if pending.where(chat_id: chat_id).count >= MAX_PENDING_PER_CHAT || pending.count >= MAX_PENDING

    if kind == :web && reply_to_message_id && research_refinement?(question)
      prior = delivered_search(chat_id, forum_thread_id, reply_to_message_id, forum_chat)&.fetch('question', nil)
      if prior.present?
        # Reserve room for the latest constraint when a thread has several refinements.
        question = "#{prior.first(1100)}\nУточнение пользователя: #{question.first(450)}"
      end
    end

    task = scope.create!(chat_id: chat_id, external_id: origin, max_attempts: 3,
                         params: { kind: kind, query: query.strip.slice(0, MAX_QUERY_LENGTH),
                                   question: question.to_s.slice(0, 1600),
                                   web_query: web_query.to_s.strip.slice(0, MAX_QUERY_LENGTH).presence,
                                   web_question: web_question.to_s.slice(0, 1600).presence,
                                   user_uid: user_uid, message_id: message_id,
                                   forum_thread_id: forum_thread_id }.to_json)
    TaskRunner.wake if defined?(TaskRunner)
    task
  end

  # Only inherit an earlier brief for a dependent instruction replying directly
  # to the recorded result. Never append arbitrary Telegram text to a search.
  def self.research_refinement?(question)
    words = question.to_s.downcase.scan(/[[:alnum:]]+/)
    return false if words.empty? || words.length > 14
    # A short source restriction can name any country, publisher or language.
    # Preserve it verbatim instead of maintaining a list of eligible sources.
    return true if words.length <= 10 && words.any? { |word| word.start_with?('источник') } &&
      (words & %w[не кроме вместо без только другие других другой]).any?
    return false unless words.any? { |word| word.match?(/\A(?:проверь(?:те)?|перепроверь|поищи|источник(?:и|ах|ам|ов)?|verify|check|sources)\z/) }

    words.all? do |word|
      word.match?(/\A(?:бот|ну|так|тогда|иди|давай|и|а|ты|это|уже|ещ[её]|сам|раз|лучше|пожалуйста|проверь(?:те)?|перепроверь|ищи|поищи|найди|возьми|используй|источник(?:и|ах|ам|ов)?|в|по|только|не|на|из|рф|(?:друг|иностранн|зарубежн|русск|российск|англоязычн)(?:ие|их|ые|ых)|please|go|verify|check|again|it|that|use|other|sources)\z/)
    end
  end

  def self.delivered_search(chat_id, thread_id, reply_id, forum_chat)
    rows = Message.where(chat_id: chat_id, message_id: reply_id, role: 'bot')
    rows = rows.where(message_thread_id: thread_id) if forum_chat || thread_id
    row = rows.first
    return unless row&.reply_to_message_id

    origin = "web_search:#{chat_id}:#{row.reply_to_message_id}"
    task = BackgroundTask.find_by(chat_id: chat_id, external_id: origin, task_type: TASK_TYPE, delivery_status: 'delivered')
    params = task&.params_hash
    return unless params && params['forum_thread_id'] == thread_id &&
                  params.dig('reply_receipt', 'message_id') == reply_id && params['kind'] == 'web'

    params
  end
  private_class_method :research_refinement?, :delivered_search

  def self.refinement_context(question, chat_id:, thread_id:, reply_id:, forum_chat:)
    return unless reply_id && research_refinement?(question)

    prior = delivered_search(chat_id, thread_id, reply_id, forum_chat)
    prior.slice('question', 'query') if prior && prior['query'].present?
  end

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
