module Agent
  class Turn
    private

    def pending_direct_page
      return if routing_text.match?(TEXT_ONLY_REQUEST)

      # A supplied URL can itself be the text being counted or reformatted.
      # Automatic reads are only for questions about the page's contents.
      url = preferred_page_url
      return unless url && !@pages_attempted.include?(url) && @tools_enabled && @user_initiated
      prompt = status_request_prose(routing_text.gsub(url, ' '))
      return if prompt.match?(/(?:не открывай|не переходи|do not open|don['’]t open)/i)
      return unless prompt.match?(/\b(?:прочитай|открой|перескажи|суммаризируй|что (?:там|по ссылке|на странице)|о ч[её]м|read|open|summari[sz]e|what(?:'s| is) (?:there|on the page))\b/i)
      return if @public_nickname_search || @last_action_payload || local_search_only? || personal_event_context? || proof_followup?
      return if @excluded_tools.include?('fetch_page') || !ToolRegistry.find('fetch_page') || @text.match?(EXPLICIT_RESEARCH)
      url
    end

    def preferred_page_url
      current = URI::DEFAULT_PARSER.extract(@text, %w[http https]).uniq
      return current.first if current.one?
      return if current.any?

      parent = proof_reply
      return unless parent
      passage = (parent['quote'].presence || parent['msg']).to_s.strip
      passage if URI::DEFAULT_PARSER.extract(passage, %w[http https]) == [passage]
    end

    def referenced_urls
      parent = proof_reply
      text = [@text, parent && (parent['quote'].presence || parent['msg'])].compact.join("\n")
      URI::DEFAULT_PARSER.extract(text, %w[http https])
    end

    def valid_search_query?(query)
      query.present? && query.length <= 600 && query.split.size <= 75
    end

    def proof_subject
      return @proof_subject if defined?(@proof_subject)

      @proof_subject = public_proof_subject
    end

    def public_proof_subject
      reply = proof_reply
      return if !reply || private_proof_followup?

      quote = reply['quote'].to_s.strip.presence
      units = reply['msg'].to_s.split(/(?<=[.!?])\s+|[\r\n;]+|,\s+(?:а|но|but)\s+/i)
      cited = units.filter_map do |unit|
        unit = unit.strip
        claim = cited_proof_claim(unit)
        next unless claim
        next if quote && ![claim, unit].any? { |part| same_proof_claim?(quote, part) }

        quote || (unit.match?(PUBLIC_PROOF_ATTRIBUTION) ? unit : claim)
      end
      return unless cited.one?

      claim = cited.first.gsub(%r{https?://\S+}i, ' ')
      claim.split.first(40).join(' ').slice(0, 360).presence
    end

    def cited_proof_claim(unit)
      if (attribution = unit.match(PUBLIC_PROOF_ATTRIBUTION))
        return unit[attribution.end(0)..].strip.presence
      end

      citation = unit.match(%r{\A\[(?<claim>[^\]]+)\]\((?<url>https://[^\s)]+)\)[.!?]?\z}i) ||
                 unit.match(%r{\A(?<claim>.+?)\s*\((?:источник:\s*)?(?<url>https://[^\s)]+)\)(?<punct>[.!?]?)\z}i)
      if citation && credible_proof_url?(citation[:url])
        return citation[:claim].strip + citation.named_captures.fetch('punct', '')
      end
      nil
    end

    def credible_proof_url?(url)
      uri = URI.parse(url)
      uri.userinfo.nil? && uri.host&.include?('.') && uri.host.match?(PUBLIC_PROOF_HOST)
    rescue URI::InvalidURIError
      false
    end

    def same_proof_claim?(first, second)
      normalize = ->(text) { text.strip.gsub(/\A[«“"]+|[»”".!?]+\z/, '') }
      normalize.call(first) == normalize.call(second)
    end

    def private_proof_followup?
      return false unless @user_initiated

      request = @text.to_s
      if proof_followup?
        return proof_reply && proof_reply.values_at('msg', 'quote').any? { |text| text.to_s.match?(PRIVATE_PROOF_SUBJECT) }
      end
      (request.match?(EXPLICIT_RESEARCH) || request.match?(FACT_LOOKUP_PREFIX)) && request.match?(PRIVATE_PROOF_SUBJECT)
    end

    def local_search_only?
      return true if @local_chat_lookup || private_proof_followup?
      return false unless @user_initiated

      request = @text.to_s.gsub(/«[^»]*»|“[^”]*”|"[^"]*"/, ' ')
      (quote_request?(request) || attribution_request?(request)) &&
        request.match?(ChatContext::LocalLookup::MEMORY_SOURCE)
    end

    def local_fact_search?
      @local_chat_lookup && HindsightMemory.fact_search?(@chat_id) &&
        !proof_followup? && !@text.match?(EXPLICIT_RESEARCH) &&
        !quote_request?(@text) && !attribution_request?(@text)
    end

    def proof_followup?
      @user_initiated && @text.to_s.match?(PROOF_FOLLOWUP)
    end

    def proof_reply
      return @proof_reply if defined?(@proof_reply)
      return unless @tool_ctx[:reply_to_message_id]

      rows = @context.is_a?(String) ? JSON.parse(@context) : @context
      topic_scoped = @tool_ctx[:forum_chat] || !@tool_ctx[:forum_thread_id].nil?
      @proof_reply = Array(rows).find do |entry|
        entry.is_a?(Hash) && entry['id'] == @tool_ctx[:reply_to_message_id] &&
          (!topic_scoped || entry['thread'] == @tool_ctx[:forum_thread_id])
      end
    rescue JSON::ParserError
      @proof_reply = nil
    end

    def public_nickname_web?
      @public_nickname_search&.fetch(:kind) == :web
    end

    def statistic_answer_ready?
      @single_public_statistic && !model_web_answer? && !@compound_recall && @pending_prerequisites.empty? &&
        !@last_action_payload && @opened_search_pages.any?
    end

    def statistic_search_output(text, discovery)
      return truncate(text) unless @statistic_search_this_iteration && !@compound_recall &&
        !@excluded_tools.include?('fetch_page') && referenced_urls.empty?

      handler = ToolRegistry.find('fetch_page')&.handler
      return truncate(text) unless handler

      @statistic_source_attempts ||= Set.new
      urls = Array(discovery).filter_map { |row| row[:link].presence }.uniq
      urls = urls.reject { |url| @pages_attempted.include?(url) || @statistic_source_attempts.include?(url) }
      jobs = urls.first(STATISTIC_SOURCE_LIMIT).map do |url|
        @statistic_source_attempts << url
        ParallelReads::Job.new(url, 'fetch_page', { 'url' => url }.freeze, handler)
      end
      return truncate(text) if jobs.empty?

      outcomes = ParallelReads.run(jobs, progress: @progress, seconds: STATISTIC_SOURCE_SECONDS)
      opened = jobs.filter_map do |job|
        outcome = outcomes.fetch(job.id)
        next unless !outcome.failed && outcome.evidence

        url, page = outcome.evidence
        next unless url == job.id

        @pages_attempted << url
        record_page(url, page)
        { url: url, page_text: page.first(4500) }
      end
      return truncate(text) if opened.empty?

      JSON.generate(discovery: truncate(text), opened_sources: opened)
    end

    def formatted_statistic(text)
      answer = JSON.parse(text.to_s)
      return unless answer.is_a?(Hash)

      value, source = answer.values_at('value', 'source')
      page = @opened_search_pages[source]
      return unless page && value.is_a?(String)
      return unless value.length.between?(1, 60) &&
        value.match?(/\A[+−\p{Sc}-]*\p{Zs}*[0-9][0-9\p{L}\p{Sc}\p{Zs}.,%‰°+−\/²³-]*\z/)
      return if integrity_violation?(value)
      return unless statistic_value_present?(value, page)

      "#{value.strip} — [источник](#{source})"
    rescue JSON::ParserError
      nil
    end

    def statistic_value_present?(value, page)
      normalize = ->(text) do
        text.gsub(/[[:space:]]+/, ' ').gsub(/(?<=\d) (?=[%‰°])/, '').tr('−', '-')
      end
      quantity = Regexp.escape(normalize.call(value).strip)
      normalize.call(page).match?(/(?<![\p{L}\d.,+\p{Sc}-])#{quantity}(?![\p{L}\d%‰°\/]|[.,]\d)/)
    end

    # Section headers delimit the supplied lyrics. Only the user's brief can
    # request research. The complete lyrics still reach the composer.
    def routing_text
      @routing_text ||= @text.to_s.split(/^\s*\[(?:verse|chorus|bridge|intro|outro|куплет|припев|бридж|интро|аутро)\b[^\]\n]*\]/i, 2).first.to_s
    end

    def video_model(request, input, route)
      # A batch may use different models. Keep the primary agent's per-call
      # selection when more than one choice appears in the brief.
      seedance = /seedance|сидэнс|сиданс/i
      return VideoGen::DEFAULT_MODEL unless request.match?(seedance)
      return input.fetch('model', VideoGen::DEFAULT_MODEL) if route.deliverable || request.match?(/\b(?:wan|ван)\b/i)
      return VideoGen::DEFAULT_MODEL if request.match?(/(?:не|без|not|without)\s+(?:#{seedance})/i)

      'seedance-2.5-flash'
    end

    def video_source_mode(request, input)
      sources = @tool_ctx[:video_references]
      return 'reference' if sources.values.any? { |asset| asset[:video_file_id] } &&
                            request.match?(/движени|повтори|референс|motion|reference/i)
      return 'reference' if sources.any? && request.match?(/(?:нов\p{L}* (?:ролик|видео)|new video).*(?:с (?:этого )?фото|из (?:этого )?видео|from (?:this )?(?:photo|video))/i)
      return 'text' if input['mode'] == 'image' && input['source_message_ids'].blank? && sources.empty?
    end

    def factual_search_required?
      return false unless @user_initiated && @tools_enabled
      return false if @direct_answer_requested
      return false if supplied_text_for_explanation? || local_search_only? || personal_event_context?
      return true if medical_factual_request?
      factual_clauses_for_evidence.any?
    end

    def supplied_text_for_explanation?
      return @supplied_text_for_explanation if defined?(@supplied_text_for_explanation)

      @supplied_text_for_explanation = begin
        request = @text.to_s.strip
        @user_initiated && (request.match?(ChatContext::EXPLICIT_SOURCE_REQUEST) || supplied_reply_text?(request))
      end
    end

    def supplied_reply_text?(request)
      return false unless request.length >= 240 && @tool_ctx[:reply_to_message_id]
      return false if request.match?(EXPLICIT_RESEARCH) || request.match?(FACT_LOOKUP_PREFIX)

      rows = @context.is_a?(String) ? JSON.parse(@context) : @context
      topic = @tool_ctx[:forum_thread_id]
      scoped_topic = @tool_ctx[:forum_chat] || !topic.nil?
      messages = Array(rows).select { |row| row.is_a?(Hash) && (!scoped_topic || row['thread'] == topic) }
      reply = messages.find { |row| row['id'] == @tool_ctx[:reply_to_message_id] && row['role'] == 'bot' }
      return false unless reply && reply['reply_to']

      messages.any? do |row|
        row['id'] == reply['reply_to'] && row['role'] == 'user' && row.dig('who', 'uid') == @user.uid &&
          row['msg'].to_s.match?(/перескажи|суммируй|об[ъь]ясни.{0,30}(?:написано|текст)|summarize|explain.{0,30}(?:says|text)/i)
      end
    rescue JSON::ParserError
      false
    end

    def unverified_fact_notice
      medical_factual_request? ? 'По лечению у меня нет надёжных данных.' : 'По второй части ответа пока нет.'
    end

    def unverified_search_reply
      'Пока не знаю ответа.'
    end

    def with_search_fallback_links(text)
      return text if @search_fallback_links.empty?

      # Put the authoritative links before model text. Even an unterminated
      # Markdown fence or HTML block in that text cannot hide the links.
      ["Ссылки на медиа, которые Telegram отклонил:\n#{@search_fallback_links.join("\n")}", text.to_s.presence].compact.join("\n\n")
    end
  end
end
