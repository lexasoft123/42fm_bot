module ChatContext
  # Resolve short, ambiguous lookups before offering an external search. A
  # recent mention alone is insufficient: common words can also be nicknames.
  class LocalLookup
    Result = Data.define(:facts, :clarify)
    LOOKUP_VERB = /поищи|найди|проверь|find|look\s+up|search\s+for/i
    PHOTO_TERM = /фото|фотографию|photos?(?:\s+of)?|pictures?(?:\s+of)?/i
    LOOKUP = /\A\s*(?:(?:пожалуйста|please),?\s+)?(?:#{LOOKUP_VERB}|#{PHOTO_TERM})[ \t]+(.+)\z/im
    MEMORY_SOURCE = /из\s+(?:фактов|памяти(?:\s+чата)?|базы\s+знаний(?:\s+чата)?)|(?:в|по)\s+(?:фактах|фактам|памяти|переписке|базе\s+знаний|истории\s+чата)|(?:в|из)\s+(?:(?:этом|нашем|этого|нашего)\s+)?чат[ае]|from\s+(?:chat\s+memory|(?:this|our)\s+chat)/i
    MEMORY_SCOPE = /\A(?:#{MEMORY_SOURCE})(?:[,:]?\s+|[!.?\s]*\z)|[,\s]+(?:#{MEMORY_SOURCE})[!.?\s]*\z/i
    WEB_SOURCE = /в\s+(?:интернете|сети|гугле)|(?:через|на)\s+(?:brave|гугл[еа]?)|онлайн|on\s+the\s+web|online/i
    NEGATED_WEB_SOURCE = /(?:не|not)\s+(?:#{WEB_SOURCE})/i
    NEGATED_WEB = /\A#{NEGATED_WEB_SOURCE}(?:,?\s+(?:(?:а|but)\s+)?|[!.?\s]*\z)|[\s,]+#{NEGATED_WEB_SOURCE}[!.?\s]*\z/i
    NEXT_DIRECTIVE = /(?:[;,\r\n]|\s+(?:и|затем|and|then)\s+)\s*(?=#{LOOKUP_VERB}|погугли|загугли|скажи|расскажи|нарисуй|создай|поставь|покажи|tell|draw|create|show)/i
    SUBJECT_PREFIX = /\A(?:(?:ч[её](?:-|\s)нить|что(?:-|\s)нибудь|факты|something|facts)\s+)?(?:(?:про|об?|about)\s+)?(?:(?:нашего|наш|our)\s+)?/i
    ALIAS_LABEL = /(?<![[:alnum:]_])(?:aka|прозвище[м]?|кличк[аеой]+|погонял[оам]+|зовут|прозвал[аи]?|называ(?:ют|ли)|он\s+же|nickname|known\s+as)(?![[:alnum:]_])/i
    CYRILLIC_ENDING = /ами|ями|ах|ях|ам|ям|ом|ем|ой|ей|ов|ев|а|я|у|ю|е|ы|и/
    MATCH_LIMIT = 48
    FACT_LIMIT = 6

    # nil leaves the regular route available. A result keeps the lookup in
    # chat even if memory has no matches.
    def self.resolve(request, history:, chat_id:, message_id:)
      body = request.to_s[LOOKUP, 1]
      return unless body

      no_web = body.match?(NEGATED_WEB)
      body = body.sub(NEGATED_WEB, '').strip
      parts = body.split(NEXT_DIRECTIVE)
      explicit_memory = no_web || parts.any? { |part| part.strip.match?(MEMORY_SCOPE) }
      web_requested = body.match?(/(?<![[:alnum:]_])(?:#{WEB_SOURCE})(?![[:alnum:]_])/i)
      return Result.new([], true) if explicit_memory && (parts.many? || web_requested)
      return if web_requested

      subject = body.gsub(MEMORY_SCOPE, '').strip.sub(/\A#{PHOTO_TERM}\s+/i, '').sub(SUBJECT_PREFIX, '')
                    .sub(/\A[«“"]+|[»”".!?]+\z/, '')
      return (Result.new([], false) if explicit_memory) unless subject.match?(/\A@?[[:alnum:]_\-]{3,48}\z/)

      stem = subject.downcase
      if stem.match?(/\A[а-яё]+\z/)
        candidate = stem.sub(/(?:#{CYRILLIC_ENDING})\z/, '')
        stem = candidate if candidate.length >= 4
      end
      token = /(?<![[:alnum:]_])(?:#{Regexp.escape(subject)}|#{Regexp.escape(stem)}(?:#{CYRILLIC_ENDING.source})?)(?![[:alnum:]_])/i
      return unless explicit_memory || recent_mention?(history, token, message_id)

      matching = matching_facts(chat_id, stem, token)
      alias_match = /#{ALIAS_LABEL}\s*[:=—–-]?\s*['"«“]?#{token}/i
      aliases, related = matching.partition do |topic, fact|
        [topic, fact].any? { |text| text.to_s.match?(alias_match) }
      end
      return if !explicit_memory && aliases.empty?

      facts = (aliases + related).first(FACT_LIMIT).map { |topic, fact| { topic: topic, fact: fact } }
      Result.new(facts, false)
    rescue ActiveRecord::ActiveRecordError => e
      LOGGER.warn "[chat=#{chat_id}] local chat lookup: #{e.class}"
      # A storage error does not make the subject public.
      Result.new([], false)
    end

    def self.recent_mention?(history, token, message_id)
      rows = history.is_a?(String) ? JSON.parse(history) : history
      Array(rows).reverse_each.any? do |row|
        row.is_a?(Hash) && row['id'] != message_id && row['role'] == 'user' &&
          !row['fwd'] && row['msg'].to_s.match?(token)
      end
    rescue JSON::ParserError
      false
    end

    def self.matching_facts(chat_id, stem, token)
      terms = [stem, stem.capitalize, stem.upcase].uniq
      conditions = terms.map { 'instr(topic, ?) > 0 OR instr(content, ?) > 0' }.join(' OR ')
      Knowledge.live.where(chat_id: chat_id).where(conditions, *terms.flat_map { |term| [term, term] })
               .order(id: :desc).limit(MATCH_LIMIT).pluck(:topic, :content)
               .select { |topic, fact| topic.to_s.match?(token) || fact.to_s.match?(token) }
    end

    private_class_method :recent_mention?, :matching_facts
  end
end
