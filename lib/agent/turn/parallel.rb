module Agent
  class Turn
    private

    def inline_recall_call?(call)
      call[:name] == 'hindsight_recall' && @user_initiated && Settings.chat_gpt&.fetch('parallel_reads', true) &&
        HindsightMemory.inline_available?(@chat_id)
    end

    def parallel_read_batch?(calls)
      return false unless @user_initiated && calls.size >= 2 && Settings.chat_gpt&.fetch('parallel_reads', true)
      ids = calls.map { |call| call[:id] }
      return false if ids.any? { |id| !id.is_a?(String) || id.empty? } || ids.uniq.size != ids.size
      keys = calls.map do |call|
        if call[:name] == 'hindsight_recall'
          return false unless ToolRegistry.find(call[:name]) && call[:input].is_a?(Hash) && HindsightMemory.available_for_lookup?(@chat_id)
          next ['hindsight_recall', @chat_id]
        end
        if call[:name] == 'knowledge_search' && HindsightMemory.fact_search?(@chat_id)
          return false unless ToolRegistry.find(call[:name]) && call[:input].is_a?(Hash) && call[:input]['query'].present?

          next ['knowledge_search', call[:input].values_at('query', 'count', 'offset')]
        end
        key = ToolRegistry.find(call[:name])&.parallel_key
        return false unless key && call[:input].is_a?(Hash) && (subject = key.call(call[:input]))
        [call[:name], subject]
      end
      keys.uniq.size == keys.size
    end

    def append_parallel_reads(messages, calls)
      jobs = []
      outputs = {}
      recall_requests = {}
      statistic_search_ids = Set.new
      @compound_recall ||= calls.any? { |call| call[:name] == 'hindsight_recall' }
      calls.each do |call|
        outputs[call[:id]] = execute_tool(call[:name], call[:input]) do |tool, input, context, route|
          statistic_search_ids << call[:id] if route.single_public_statistic
          args = JSON.parse(JSON.generate(input), freeze: true)
          handler = tool.handler
          if tool.name == 'hindsight_recall'
            request = HindsightMemory.inline_request(context, args)
            unless request
              @inline_recall_reply = HindsightMemory::OFFLINE
              @parallel_evidence[[tool.name, args]] = ParallelReads::Outcome.new(@inline_recall_reply, nil, true)
              next @inline_recall_reply
            end
            recall_requests[call[:id]] = request
            handler = ->(*) { HindsightMemory.inline_read(request) }
          elsif tool.name == 'knowledge_search'
            handler = ->(query, read_context) do
              ActiveRecord::Base.connection_pool.with_connection do
                tool.handler.call(query, chat_id: context[:chat_id], native_only: true, record_fact_search: read_context[:record_fact_search])
              end
            end
          end
          jobs << ParallelReads::Job.new(call[:id], tool.name, args, handler)
          nil
        end
      end
      interrupt_for_correction! unless jobs.empty?
      outcomes = ParallelReads.run(jobs, progress: @progress, seconds: recall_requests.empty? ? ParallelReads::BATCH_SECONDS : HindsightMemory::INLINE_SECONDS)
      @progress.checkpoint! if @progress.respond_to?(:checkpoint!)
      jobs.each do |job|
        result = outcomes.fetch(job.id)
        if (request = recall_requests[job.id]) && !result.failed
          raw = JSON.parse(result.text) rescue nil
          rendered = HindsightMemory.render(request, raw)
          @inline_recall_results << [request, raw, rendered, "#{job.name} #{job.args.to_json}"]
          result = result.with(text: rendered, failed: rendered == HindsightMemory::OFFLINE || raw['sources'].blank? || rendered == HindsightMemory::MISS)
        end
        text = result.text
        @inline_recall_reply = text if job.name == 'hindsight_recall'
        @parallel_evidence[[job.name, job.args]] = result
        if %w[weather hindsight_recall knowledge_search].include?(job.name) && !result.failed
          @read_dependencies.record(:read, "#{job.name} #{job.args.to_json}", text)
        end
        if job.name == 'knowledge_search' && !result.failed && result.evidence
          @fact_lookup_refs["#{job.name} #{job.args.to_json}"] = result.evidence
        end
        @batch_read_kinds.add(%w[google_search fetch_page].include?(job.name) ? :web : :read)
        if job.name == 'google_search'
          record_search_discovery(*result.evidence) if result.evidence
          outputs[job.id] = if statistic_search_ids.include?(job.id)
            statistic_search_output(text, result.evidence&.last)
          else
            truncate(text)
          end
        elsif job.name == 'fetch_page'
          url = job.args.fetch('url')
          @pages_attempted << url
          record_page(*result.evidence) if result.evidence
          @failed_direct_page = result.failed || text == WebSearch::PAGE_UNAVAILABLE if url == preferred_page_url
          outputs[job.id] = text.first(16_000)
        else
          record_weather_evidence(job.args, text) if job.name == 'weather' && !result.failed
          outputs[job.id] = truncate(text)
        end
      end
      replies = calls.map { |call| build_tool_result_message(call[:id], outputs.fetch(call[:id])) }
      if anthropic?
        messages << { role: 'user', content: replies.flat_map { |reply| reply.fetch(:content) } }
      else
        messages.concat(replies)
      end
    end

    def incomplete_parallel_reads?
      @parallel_evidence.each_value.any?(&:failed)
    end

    def discovery_page?(url)
      @search_queries_by_url.key?(url) && !referenced_urls.include?(url)
    end

    def partial_parallel_reply
      @parallel_evidence.map do |(name, args), result|
        if name == 'weather'
          result.failed ? "Не удалось получить погоду для #{args['city']}." : result.text
        elsif name == 'google_search'
          unverified_search_reply
        elsif name == 'hindsight_recall'
          result.failed ? 'В памяти нет подтверждённого ответа.' : result.text
        elsif name == 'knowledge_search'
          result.failed ? 'Не удалось получить факты чата.' : result.text
        else
          url = args.fetch('url')
          if discovery_page?(url)
            unverified_search_reply
          elsif result.failed
            "Не удалось прочитать #{url}."
          else
            excerpt = result.evidence&.last || (JSON.parse(result.text)['page_text'] rescue nil)
            "#{url} — «#{excerpt.to_s.squish.truncate(300)}»"
          end
        end
      end.uniq.join("\n")
    end

    def use_search_synthesis?(text)
      # An unavailable sibling should not replace a grounded answer with a list of raw facts.
      if @parallel_evidence.keys.all? { |name, _| name == 'knowledge_search' } &&
         @parallel_evidence.values.any? { |result| !result.failed && result.evidence.present? }
        return text.present? && !integrity_violation?(text)
      end
      return false if text.blank?
      if model_web_answer?
        return @parallel_evidence.all? do |(name, args), result|
          !result.failed || (name == 'google_search' && @search_result_urls.any?) ||
            (name == 'fetch_page' && discovery_page?(args['url']))
        end
      end

      return false if @opened_search_pages.empty? || integrity_violation?(text)
      return false unless @parallel_evidence.keys.all? do |name, args|
        (name == 'knowledge_search' && @parallel_evidence[[name, args]].failed) ||
          name == 'google_search' || (name == 'fetch_page' && discovery_page?(args['url']))
      end

      # A failed discovery read does not invalidate a draft grounded in
      # the pages that were actually opened.
      citations = URI::DEFAULT_PARSER.extract(text, %w[http https])
      citations.any? && citations.all? do |url|
        @opened_search_pages.include?(url) || @opened_search_pages.include?(url.sub(/[)\].,;!?]+\z/, ''))
      end
    end
  end
end
