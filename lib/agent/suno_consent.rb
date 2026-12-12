require 'json'

module Agent
  # A visible attachment gives a tool a possible source. Only the user's
  # instruction or confirmation establishes which operation may use it.
  module SunoConsent
    OPT_OUT = /\A(?:(?:я\s+)?просто\s+(?:делюсь|показываю|восхваляю)[^.!?]*[,–—]\s*)?(?:делать ничего не надо|ничего не делай|не запускай(?: ничего)?|do nothing)[.!]?\z/i
    FEEDBACK_SOURCE = /\A\s*(?:(?:пожалуйста|please),?\s+)?(?:оцени|разбери|проанализируй|объясни|как тебе|что думаешь|review|explain|what do you think)[^:\n]*[:\n]/i
    LITERAL_LYRICS = /(?:вот\s+(?:готовые\s+)?слова|готовые слова|эти слова|текст припева|lyrics)\s*[:\n]/i
    SONG_SECTION = /^\s*\[(?:verse|chorus|bridge|intro|outro|куплет|припев|бридж|интро|аутро)\b[^\]\n]*\]/i
    CONFIRMATION = /\A(?:да(?:,?\s+давай)?|давай|согласен|согласна|подтверждаю|ок(?:ей)?|запускай|yes|go ahead)[.!\s]*\z/i
    REQUEST_PREFIX = /\A\s*(?:(?:пожалуйста|давай(?:те)?|можешь|можете|можно(?!\s+ли\b)|хочу|прошу|мне нужен|мне нужна|мне нужно|please|can you|could you|would you)\s*[,]?\s*)+/i
    OFFER_PREFIX = /\A\s*(?:хочешь\s*[,]?\s*(?:я\s+)?|могу\s+|предлагаю\s+|(?:shall|should|can)\s+i\s+|want me to\s+)/i
    INFINITIVE = /\A[а-яё]+(?:ть|ти)\b/i
    DESCRIPTOR = /(?!(?:не|без|no|without)\b)\S+/i
    SONG_DESCRIPTOR = /(?!(?:не|без|no|without|текст\w*|слов\w*|припев\w*|куплет\w*|lyrics?|text|words|chorus|verse)\b)[[:alpha:]0-9-]+/i
    BUNDLED_COVER = /(?:\bс\s+обложкой\b|\bwith\s+cover\s+art\b)/i
    FIRST_PERSON_PROPOSALS = {
      'сделаю' => 'сделать', 'добавлю' => 'добавить', 'уберу' => 'убрать',
      'переделаю' => 'переделать', 'сконвертирую' => 'сконвертировать',
      'нарисую' => 'нарисовать', 'подпою' => 'подпеть', 'разделю' => 'разделить',
      'напишу' => 'написать', 'спою' => 'спеть', 'сочиню' => 'сочинить'
    }.freeze

    OPERATIONS = {
      'add_vocals' => /\A(?:
        (?:подпой(?:те)?|подпеть)\b |
        (?:добавь(?:те)?|добавить|наложи(?:те)?|наложить|запиши(?:те)?|записать|сделай(?:те)?|сделать|add|record)
          \s+(?:#{DESCRIPTOR}\s+){0,3}(?:вокал\w*|голос\w*|vocals?)\b |
        (?:спой(?:те)?|спеть|sing)\s+(?:поверх|под\s+этот|over\b)
      )/ix,
      'cover_audio' => /\A(?:
        (?:кавер|аранжировк[ау]|кавернуть|каверни)(?:\s+на\s+[^?!.]+|[.!?\s]*\z) |
        (?:сделай(?:те)?|сделать|запиши(?:те)?|записать|спой(?:те)?|спеть|make|record)
          \s+(?:#{DESCRIPTOR}\s+){0,3}(?:кавер\w*|аранжировк\w*|cover)\b(?!\s+art\b) |
        (?:переделай(?:те)?|переделать|перепой(?:те)?|перепеть|remix|rework)
          \s+(?:(?:этот|эту|the)\s+)?(?:(?:трек|песню|это|track|song)\s+)?
          (?:в|под|на|как|into|in|as)\s+(?!(?:wav|wave|вав)\b)\S+ |
        (?:сделай(?:те)?|сделать|make)\s+(?:(?:этот|эту|это|трек|песню|it)\s+)?
          (?:в\s+стиле|in\s+the\s+style\s+of)\s+\S+
      )/ix,
      'compose_song' => /\A(?:
        сочини[.!\s]*\z |
        (?:спой(?:те)?|спеть|sing)\s+(?:(?:мне|нам)\s+)?(?:про|о|об|about)\s+\S+ |
        (?:сочини(?:те)?|сочинить|сочиним|compose|спой(?:те)?|спеть|запиши(?:те)?|записать|
          напиши(?:те)?|написать|напишем|создай(?:те)?|создать|сгенерируй(?:те)?|сгенерировать|
          сделай(?:те)?|сделать|сделаем|write|sing|generate|make)
          \s+(?:#{SONG_DESCRIPTOR}\s+){0,4}(?:песн[юяе]|трек|музыку|композицию|инструментал|рэп|блюз|шансон|song|track|music)\b
      )/ix,
      'cover_art' => /\A(?:
        (?:обложку|cover\s+art)(?:[.!?\s]*\z|\s+(?:к|для|на|for)\s+\S+) |
        (?:нарисуй(?:те)?|нарисовать|сделай(?:те)?|сделать|создай(?:те)?|создать|
          сгенерируй(?:те)?|сгенерировать|draw|make|generate)
          \s+(?:#{DESCRIPTOR}\s+){0,3}(?:обложку|cover\s+art)\b
      )/ix,
      'convert_to_wav' => /\A(?:
        (?:в\s+)?(?:wav|wave|вав|несжатый|для\s+микса)[.!?\s]*\z |
        (?:конвертируй(?:те)?|конвертировать|сконвертируй(?:те)?|сконвертировать|сделай(?:те)?|сделать|
          переведи(?:те)?|перевести|экспортируй(?:те)?|экспортировать|convert|export)
          \s+(?:#{DESCRIPTOR}\s+){0,4}(?:wav|wave|вав)\b
      )/ix,
      'separate_vocals' => /\A(?:
        (?:минус|караоке|стемы|stems)[.!?\s]*\z |
        (?:сделай(?:те)?|сделать|make)\s+(?:#{DESCRIPTOR}\s+){0,3}(?:минус\w*|караоке|стем\w*|stems?|karaoke)\b |
        (?:убери(?:те)?|убрать|вырежи(?:те)?|вырезать|выдели(?:те)?|выделить|
          раздели(?:те)?|разделить|отдели(?:те)?|отделить|separate|remove|isolate|split)
          \s+(?:#{DESCRIPTOR}\s+){0,3}(?:вокал\w*|голос\w*|минус\w*|караоке|дорожк\w*|стем\w*|vocals?|stems?|karaoke)\b
      )/ix
    }.freeze

    module_function

    def instruction_text(request)
      request.split(LITERAL_LYRICS, 2).first.to_s.split(SONG_SECTION, 2).first.to_s
    end

    def operations_for(text, audio:, context:, reply_id:, forum_thread_id:, user_uid:)
      request = text.to_s.strip
      return [] if request.match?(OPT_OUT) || request.match?(FEEDBACK_SOURCE)

      authorization_text = instruction_text(request)
      requested = operations_in(authorization_text)
      return requested unless requested.empty? && request.match?(CONFIRMATION)

      confirmed_operations(audio, context, reply_id, forum_thread_id, user_uid)
    end

    def confirmed_operations(audio, context, reply_id, forum_thread_id, user_uid)
      return [] unless reply_id && user_uid

      rows = context.is_a?(String) ? JSON.parse(context) : context
      return [] unless rows.is_a?(Array)

      topic_rows = rows.select do |row|
        row.is_a?(Hash) && (!forum_thread_id || row['thread'] == forum_thread_id)
      end
      offer = topic_rows.find { |row| row['id'] == reply_id && row['role'] == 'bot' }
      return [] unless offer && !offer['fwd']

      prior = topic_rows.find do |row|
        row['id'] && row['id'] == offer['reply_to'] && row['role'] == 'user' && row.dig('who', 'uid') == user_uid
      end
      return [] unless prior

      proposal = offer['msg'].to_s.strip
      return [] unless proposal.match?(OFFER_PREFIX) || (proposal.match?(INFINITIVE) && proposal.end_with?('?'))
      return [] if proposal.match?(/(?:\bили\b|\bor\b)/i)

      actions = operations_in(proposal, proposal: true)
      return [] unless actions.one?
      return actions == ['compose_song'] ? actions : [] unless audio

      source_id = audio[:message_id]
      source_bound = source_id && [prior['id'], prior['reply_to'], reply_id].include?(source_id)
      audio[:source] == :message || source_bound ? actions : []
    rescue JSON::ParserError
      []
    end

    def operations_in(text, proposal: false)
      prose = text.gsub(/```.*?```|`[^`]*`|«[^»]*»|“[^”]*”|"[^"]*"|\([^)]*\)|\[[^\]]+\]/m, ' ')
      clauses = prose.split(/(?:[,;.!?]\s+|\s+(?:и|and)\s+|\n+)/i)
      clauses.flat_map do |clause|
        instruction = clause.strip
        if proposal
          instruction = instruction.sub(OFFER_PREFIX, '').sub(/\A[а-яё]+\b/i) do |verb|
            FIRST_PERSON_PROPOSALS.fetch(verb.downcase, verb)
          end
        elsif instruction.match?(REQUEST_PREFIX)
          instruction = instruction.sub(REQUEST_PREFIX, '')
        elsif instruction.match?(INFINITIVE)
          next []
        end
        actions = OPERATIONS.filter_map { |action, pattern| action if pattern.match?(instruction) }
        actions << 'cover_art' if actions.any? && instruction.match?(BUNDLED_COVER)
        actions
      end.uniq
    end
  end
end
