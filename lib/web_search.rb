module WebSearch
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
                   question:, web_query: nil, web_question: nil)
    return unless enabled? && KINDS.include?(kind) && query.is_a?(String) && query.strip.present?

    scope = BackgroundTask.where(task_type: TASK_TYPE)
    origin = "web_search:#{chat_id}:#{message_id}" if message_id.is_a?(Integer) && message_id.positive?
    if origin && (existing = scope.find_by(external_id: origin))
      return existing if existing.status == 'pending'
      return
    end
    pending = scope.pending
    return if pending.where(chat_id: chat_id).count >= MAX_PENDING_PER_CHAT || pending.count >= MAX_PENDING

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

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
