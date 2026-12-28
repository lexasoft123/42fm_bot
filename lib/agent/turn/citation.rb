module Agent
  class Turn
    private

    def exact_quote_request?
      @user_initiated && request_clauses.any? { |clause| quote_request?(clause) }
    end

    def quote_request?(text)
      !language_or_creative_quote?(text) &&
        text.to_s.match?(/(?:процитируй|цитируй|(?:дай|приведи|найди|покажи|пришли|повтори|напомни|привести|нужна|нужен)[^.!?]{0,80}(?:цитат|дословн|точн\S*\s+(?:строк|текст))|\A\s*(?:цитат[ау]|дословно|quote)\b|(?:give|find|show|repeat)[^.!?]{0,60}\b(?:quote|quotation|verbatim)\b)/i)
    end

    def attribution_request?(text)
      !language_or_creative_quote?(text) &&
        text.to_s.match?(/(?:что\s+(?:писа[лн]|говори[лн]|сказа[лн])|what\s+did.{1,80}\b(?:write|say)\b)/i)
    end

    def language_or_creative_quote?(text)
      text.to_s.match?(/\A\s*(?:(?:пожалуйста|please),?\s+)?(?:переведи|translate|спой|исполни|озвучь|sing|perform|(?:сочини|придумай|invent|write)\b[^.!?;]{0,80}(?:цитат|реплик|quote|line))/i)
    end

    def quoted_passages(text)
      text.to_s.scan(/«([^»]+)»|“([^”]+)”|"([^"\n]+)"/).map { |parts| parts.compact.first.to_s.strip }.reject(&:empty?)
    end

    def quote_history_rows(value)
      rows = value.is_a?(String) ? JSON.parse(value) : value
      return [] unless rows.is_a?(Array)
      topic = @tool_ctx[:forum_thread_id]
      rows.select do |row|
        row.is_a?(Hash) && row['id'].is_a?(Integer) && row['id'] != @tool_ctx[:message_id] &&
          %w[user bot].include?(row['role']) && !row['fwd'] && row['msg'].is_a?(String) &&
          (!(@tool_ctx[:forum_chat] || topic) || row['thread'] == topic)
      end
    rescue JSON::ParserError
      []
    end

    def quote_explanation_requested?
      @text.to_s.match?(/объясни|объяснение|поясни|разбери|что.{0,30}(?:значит|означает)|explain|interpret|what.{0,25}mean/i)
    end

    def compound_quote_request?
      request_clauses.size > 1 || @text.to_s.match?(/\s(?:и|and)\s+(?:когда|где|кто|укажи|назови|when|where|who|tell|give|say)\b/i)
    end

    def split_quote_answer(text)
      return [text, nil] unless quote_explanation_requested? || compound_quote_request?

      # Prefer the explicit section, so quoted words inside the explanation
      # are not mistaken for another citation that needs to be sourced.
      citation, marker, explanation = text.partition(/(?:\A|\n)\s*(?:пояснение|объяснение|explanation|ответ|answer)\s*:\s*/i)
      return [citation, explanation.strip] unless marker.empty?

      return [text, nil] unless quoted_passages(text).one?
      citation, _, explanation = text.partition(/(?<=[»”"])[.!?]?\s+(?=[[:upper:]])/)
      [citation, explanation.strip.presence]
    end

    def sourced_quote_companion(companion)
      return if companion.blank? || integrity_violation?(companion)

      if local_search_only?
        rows = quote_history_rows(@context) + @loaded_quote_rows
        rows.each do |row|
          sentence = row['msg'].split(/(?<=[.!?])\s+|\n+/).find { |part| part.strip == companion }
          return "#{companion} (сообщение ##{row['id']})" if sentence
        end
      else
        @text_search_sources.each do |entry|
          entry[:sources].each do |source|
            excerpt = source.values_at(:snippet, :title).find { |part| part.to_s.include?(companion) }
            return "#{excerpt}\n#{source[:link]}" if excerpt
          end
        end
      end
      nil
    end

    def sourced_quote_reply(text)
      quotes = quoted_passages(text).uniq
      return if quotes.empty?

      if local_search_only?
        rows = (quote_history_rows(@context) + @loaded_quote_rows).uniq { |row| row['id'] }
        lines = quotes.map do |quote|
          matches = rows.select { |row| row['msg'].include?(quote) }
          return if matches.empty?
          labels = matches.map do |row|
            who = row['who'] || {}
            name = who['name'] || ChatContext.display_name(name: who['username'], first_name: who['first_name'], last_name: who['last_name'])
            name == 'unknown' ? "сообщение ##{row['id']}" : "сообщение ##{row['id']} от #{name}"
          end
          "«#{quote}» (#{labels.join(', ')})"
        end
        return lines.join("\n")
      end

      sources = @text_search_sources.flat_map { |entry| entry[:sources] }
      quotes.map do |quote|
        source = sources.find { |item| item.values_at(:title, :snippet).any? { |part| part.to_s.include?(quote) } }
        return unless source
        # The source excerpt may identify the speaker. Never carry a model's
        # additional attribution into the answer just because the words match.
        excerpt = source[:snippet].to_s.include?(quote) ? source[:snippet] : source[:title]
        "#{excerpt}\n#{source[:link]}"
      end.uniq.join("\n\n")
    end
  end
end
