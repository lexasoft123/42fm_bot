require_relative 'hindsight_fact_ranker'
require 'socket'
require 'digest'
require 'securerandom'
require 'timeout'

module HindsightMemory
  TOOLS = %w[hindsight_recall hindsight_reflect].freeze
  DIRECTORY = 'db/hindsight-skills'.freeze
  MISS = 'Не нашёл достаточно подтверждённых сведений в памяти чата.'.freeze
  OFFLINE = 'Память Hindsight сейчас недоступна.'.freeze
  def self.configured_chat?(chat)
    return false unless defined?(Settings) && Settings.respond_to?(:knowledge)
    configured = (Settings.knowledge || {})['hindsight_chat_id']
    chat.is_a?(Integer) && configured.is_a?(Integer) && configured == chat
  end

  def self.enabled?(chat)
    configured_chat?(chat) && File.directory?(DIRECTORY)
  end

  FACT_SEARCH_SECONDS = 2.5

  def self.fact_search?(chat)
    configured_chat?(chat) && Settings.respond_to?(:knowledge) && Settings.knowledge&.fetch('hindsight_fact_search', false) == true
  end

  # A valid empty result is distinct from an unavailable bank.
  def self.search_facts(query, chat_id:, top_k:, offset: 0)
    return unless fact_search?(chat_id)
    return [] if query.to_s.strip.empty?

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    request = { mode: 'facts', chat_id: chat_id, question: query.to_s.strip[0, 1200],
                expires: Time.now.to_f + FACT_SEARCH_SECONDS }
    line = Timeout.timeout(FACT_SEARCH_SECONDS) do
      UNIXSocket.open(File.join(DIRECTORY, 'recall.sock')) do |socket|
        socket.puts(JSON.generate(request))
        socket.gets(32_769)
      end
    end
    raise IOError unless line&.end_with?("\n") && line.bytesize <= 32_768

    response = JSON.parse(line)
    refs = response['sources'] if response.is_a?(Hash) && response['chat_id'] == chat_id && response['status'] == 'ok'
    facts = refs == [] ? [] : live_source_rows(chat_id, refs)
    raise IOError unless facts

    matches = HindsightFactRanker.rank(request[:question], facts).drop(offset).first(top_k)
    elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    LOGGER.info "[chat=#{chat_id}] hindsight_facts: matches=#{matches.size} total_ms=#{elapsed} ids=#{matches.map(&:id).join(',')}" if defined?(LOGGER)
    matches
  rescue SystemCallError, IOError, Timeout::Error, JSON::ParserError
    LOGGER.warn "[chat=#{chat_id}] hindsight_facts: unavailable" if defined?(LOGGER)
    nil
  end

  # Suppress new paid lookups briefly after a verified billing rejection.
  # Keep enabled? separate so already completed answers can still be delivered.
  def self.available_for_lookup?(chat, now: Time.now)
    return false if fact_search?(chat) || !enabled?(chat)
    return false if File.exist?(File.join(DIRECTORY, ".pause-lookup-#{chat}"))

    age = now - File.mtime(File.join(DIRECTORY, ".provider-402-#{chat}"))
    !age.between?(0, 300)
  rescue Errno::ENOENT
    true
  end

  # Only split explicit second questions. Never split an ordinary list of nouns.
  CLAUSE = /(?:,?\s+(?:и|а|and)\s+|[?;]\s*)(?=(?:(?:в|на|над|с|со|у|к|о|об|от|из|за|для|по|под|перед|про|без)\s+)?(?:как(?:ой|ая|ое|ие|ую|ого|ому|им|ом|их|ими)?|кто|кого|кем|кому|что|чем|чём|чего|чему|где|когда|почему|зачем|куда|откуда|сколько|who|what|how|where|when|why|which)\b(?![-‑]))/i

  def self.clauses(text)
    parts = text.to_s.split(CLAUSE)
    parts if parts.size == 2 && parts.all? { |part| part.scan(/[[:alnum:]]+/).size >= 2 }
  end

  def self.augment(text, chat, initial)
    parts = clauses(text)
    return initial unless parts && !initial.empty?
    facts = JSON.parse(initial)
    extra = parts.flat_map { |part| KnowledgeBase.search(part, chat_id: chat, top_k: 2) }
    (facts + extra.map { |row| { 'topic' => row.topic, 'fact' => row.content } }).uniq.to_json
  end

  # Pass identifiers only. Resolve the actual, same-chat rows before enqueue and
  # recheck their fingerprints in the worker and again at Telegram delivery.
  def self.context_refs(raw, chat)
    entries = JSON.parse(raw.to_s)
    return [] unless entries.is_a?(Array)
    entries.first(12).filter_map do |entry|
      next unless entry.is_a?(Hash) && entry['topic'].is_a?(String) && entry['fact'].is_a?(String)
      id = Knowledge.live.where(chat_id: chat, topic: entry['topic'], content: entry['fact']).minimum(:id)
      [id, Digest::SHA256.hexdigest(entry['topic'] + "\0" + entry['fact'])] if id
    end.uniq
  rescue JSON::ParserError
    []
  end

  INLINE_SECONDS = 60
  InlineRequest = Data.define(:chat_id, :params_hash)

  def self.inline_available?(chat)
    available_for_lookup?(chat) && File.socket?(File.join(DIRECTORY, 'recall.sock'))
  end

  def self.inline_request(ctx, args)
    question = (ctx[:memory_question] || ctx[:original_request_text]).to_s.strip
    return unless ctx[:user_initiated] && inline_available?(ctx[:chat_id]) &&
      ctx[:message_id].to_i.positive? && question.length.between?(1, 1200)
    target = args['target']
    author = %w[reply_author reply_author_profile].include?(target)
    return if author && !ctx[:reply_to_message_id].is_a?(Integer)
    params = { 'mode' => 'recall', 'chat_id' => ctx[:chat_id], 'question' => question, 'origin' => ctx[:message_id],
      'context_refs' => context_refs(ctx[:image_prompt_knowledge], ctx[:chat_id]), 'forum_thread_id' => ctx[:forum_thread_id],
      'recall_subject' => ctx[:recall_subject], 'named_profile' => target == 'named_profile',
      'profile_candidate_reply_id' => (ctx[:reply_to_message_id] if %w[question_subject named_profile].include?(target)),
      'reply_author_message_id' => (ctx[:reply_to_message_id] if author), 'reply_author_profile' => target == 'reply_author_profile',
      'reply_author_question' => ((args['reply_author_question'].presence || question)[0,1200] if author) }.compact
    InlineRequest.new(ctx[:chat_id], params.freeze)
  end

  def self.inline_read(request)
    UNIXSocket.open(File.join(DIRECTORY, 'recall.sock')) do |socket|
      socket.puts(JSON.generate(request.params_hash.merge('expires' => Time.now.to_f + INLINE_SECONDS)))
      line = socket.gets(32_769)
      raise IOError, 'Incomplete memory response' unless line&.end_with?("\n") && line.bytesize <= 32_768
      line
    end
  end

  def self.enqueue(mode, ctx, reply_author_question: nil, profile: false, profile_candidate: false, named_profile: false)
    return OFFLINE unless enabled?(ctx[:chat_id]) && ctx[:user_initiated]
    return 'Память Hindsight временно недоступна. Проверь факты чата через knowledge_search.' unless available_for_lookup?(ctx[:chat_id])
    origin = ctx[:message_id]
    question = (ctx[:memory_question] || ctx[:original_request_text]).to_s.strip
    return 'Нужен короткий вопрос о памяти чата.' unless origin.is_a?(Integer) && origin.positive? &&
      !question.empty? && question.length <= 1200
    author_lookup = mode == 'recall' && reply_author_question.is_a?(String) && reply_author_question.strip.present?
    if author_lookup && !ctx[:reply_to_message_id].is_a?(Integer)
      return 'Уточни, об авторе какого сообщения идёт речь.'
    end
    scope = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: 'hindsight_memory')
    task = scope.where("json_extract(params, '$.origin') = ?", origin).order(:id).last
    if task && task.status != 'pending'
      return Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(task)])
    end
    unless task
      return 'В очереди уже есть запросы к памяти. Попробуй позже.' if scope.pending.limit(3).count >= 3
      job_status = ctx[:telegram_job_status]&.call
      task = scope.create!(max_attempts: 24, delivery_status: 'pending', telegram_job_status_id: job_status&.id, params: {
        mode: mode, origin: origin, question: question, ticket: SecureRandom.hex(16),
        context_refs: mode == 'recall' ? context_refs(ctx[:image_prompt_knowledge], ctx[:chat_id]) : [],
        recall_subject: (ctx[:recall_subject].presence if mode == 'recall' && !author_lookup),
        profile_candidate_reply_id: (ctx[:reply_to_message_id] if mode == 'recall' && (profile_candidate || named_profile) && !author_lookup),
        named_profile: (true if mode == 'recall' && named_profile),
        reply_author_profile: (true if author_lookup && profile),
        reply_author_message_id: (ctx[:reply_to_message_id] if author_lookup),
        reply_author_question: (reply_author_question.strip[0, 1200] if author_lookup),
        forum_thread_id: ctx[:forum_thread_id]
      }.compact.to_json)
    end
    Agent::ToolResult.action(status: 'queued', action: 'memory_lookup', task_id: task.id,
      task_type: task.task_type, phase: 'queued', delivery: 'pending',
      user_text: "Проверяю память чата. #{mode == 'reflect' ? 'Сопоставление фактов может занять минуту или дольше. ' : ''}Пришлю ответ отдельно (задача ##{task.id}).")
  end

  def self.result_path(task)
    token = task.params_hash.fetch('ticket')
    raise ArgumentError, 'invalid memory ticket' unless /\A[0-9a-f]{32}\z/.match?(token)
    File.join(DIRECTORY, "#{Integer(task.id)}-#{token}.json")
  end

  # Only the current SQLite fact may be quoted. If any cited row changed
  # since reflection, suppress the entire synthesized answer.
  def self.render(task, result)
    return OFFLINE unless result.is_a?(Hash) && result['chat_id'] == task.chat_id && result['status'] == 'ok'
    refs = result['sources']
    if refs == [] && task.params_hash['mode'] == 'recall'
      case result['clarification']
      when 'profile_reply'
        return 'Попроси досье в ответ на сообщение этого участника.'
      when 'profile_subject'
        return 'О ком собрать досье? Укажи @ник участника или попроси досье в ответ на его сообщение.'
      end
    end
    if refs == [] && task.params_hash['mode'] == 'recall' && task.params_hash['question'].to_s.match?(/\bпрапор(?:а|у|ом|е|ы|ов|ам|ами|ах)?\b/i)
      return 'По фактам чата не могу надёжно установить, кого называют «прапором».'
    end
    if refs == [] && task.params_hash['mode'] == 'recall' && task.params_hash['question'].to_s.match?(/\b(?:сказал[аи]?|говорил[аи]?|писал[аи]?)\b/i)
      return 'В памяти чата не нашёл подтверждённого высказывания этого участника по теме.'
    end
    if refs == [] && task.params_hash['mode'] == 'recall' &&
       task.params_hash['question'].to_s.match?(/(?:что (?:такое|значит|означает)|дай определение|объясни (?:слово|термин)|what does .+ mean)/i)
      return 'В фактах чата определения нет. В какой фразе встретилось это слово?'
    end
    return MISS unless refs.is_a?(Array) && refs.size <= 64

    facts = live_source_rows(task.chat_id, refs)
    return MISS unless facts
    answer = result['answer'].to_s.strip
    return MISS if answer.empty?
    "#{answer[0, 1800]}\n\nФакты чата: #{facts.first(8).map { |f| "##{f.id}" }.join(', ')}"
  end

  def self.live_source_rows(chat_id, refs)
    return unless refs.is_a?(Array) && refs.size.between?(1, 512)
    return unless refs.all? { |r| r.is_a?(Array) && r.size == 2 && r.first.is_a?(Integer) && r.last.is_a?(String) }
    scope = Knowledge.live.where(chat_id: chat_id)
    rows = scope.where(id: refs.map(&:first)).index_by(&:id)
    refs.map do |id, hash|
      row = rows[id]
      return unless row && Digest::SHA256.hexdigest(row.topic + "\0" + row.content) == hash
      row
    end
  end
end
