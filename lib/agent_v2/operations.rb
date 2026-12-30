require_relative '../web_search'
require_relative '../web_search/public_fetch'

module AgentV2
  # Only transport, source resolution and preconditions live here. The executor
  # never chooses a substitute tool, subject, asset, model or edit mode.
  module Operations
    private

    def operation_context(tool, args, route, scope)
      context = @ctx.dup
      case tool.name
      when 'google_search'
        context[:record_text_search] = method(:record_links)
        if args['media_type'] == 'reference'
          images = @references.values
          @deadline ||= WebSearch.now + WebSearch::MAX_IMAGE_REFERENCE_SECONDS
          context.merge!(record_image_references: method(:record_images), reference_deadline: @deadline,
            reference_slots: WebSearch::MAX_IMAGE_REFERENCES - images.size,
            reference_bytes: WebSearch::PublicFetch::MAX_IMAGE_BYTES - images.sum { |img| img.fetch(:byte_size) },
            reference_digests: images.map { |img| img.fetch(:digest) })
        end
      when 'fetch_page'
        context[:record_page] = ->(url, text) { @sources.record(:web, url, text) }
      when 'knowledge_search'
        if HindsightMemory.fact_search?(@chat)
          context[:native_only] = true
          context[:record_fact_search] = ->(refs) { @refs["knowledge_search #{args.to_json}"] = refs }
        end
      when 'generate_image'
        if args['reference_ids'].present?
          ids = args['reference_ids']
          return unless ids.uniq.size == ids.size && (ids - @references.keys).empty?
          context.merge!(reference_images: @references.values_at(*ids), required_reference_count: ids.size,
            image_reference_key: [@ctx[:message_id], *scope].join(':'))
        end
      when 'generate_video'
        _, origin, span = scope
        context[:video_output] = [origin || 0, span.begin, span.end] if span
      when 'compose_song'
        context[:song_brief_id] = route.source&.fetch('id') || @ctx[:message_id] if scope.one?
      end
      return context if read?(tool.name, args)

      return unless authorized?
      context[:request_text] = route.source.fetch('msg') if route.source
      if tool.effect == :paid
        context[:harness_outputs] = @outputs.fetch(tool.name)
        context[:harness_output] = route.deliverable ? route.deliverables.index(route.deliverable) : 0
        context[:media_queue] = MediaQueue.new(@options, scope) unless HindsightMemory::TOOLS.include?(tool.name)
      end
      return context if route.prerequisite == 'none' && !@prerequisites[scope]

      # Only an explicitly dependent action requires a source review. It cannot
      # authorize spending or inspect an ordinary chat or search answer.
      dependency = [route.prerequisite, route.lookup_condition]
      @prerequisites[scope] ||= dependency
      return unless @prerequisites[scope] == dependency
      request = [@text, route.source&.fetch('msg')].compact.join("\n")
      consumed = args.slice(*(tool.evidence_arguments || tool.parameters.keys.map(&:to_s)))
      consumed['condition'] = route.lookup_condition if route.lookup_condition
      citations = @sources.verify(route.prerequisite, request, tool.name, consumed) do |payload, prompt|
        @checkpoint.call
        @metrics[:reviews] = @metrics.fetch(:reviews, 0) + 1
        Timeout.timeout(25) do
          GptMaster.new([{ role: 'user', content: payload }], setting: 'agent', system_prompt: prompt,
            purpose: 'agent', chat_id: @chat, user_uid: @user.uid, debug_dump: false,
            report_errors: false, extended_thinking: false).call
        end
      end
      return unless citations
      context.merge(verified_sources: citations, verified_kind: route.prerequisite,
        verified_request: request, verified_fact_refs: @refs.values.flatten(1).uniq.presence)
    end

    def record_links(_query, rows)
      @urls |= rows.filter_map { |row| row[:link] if WebSearch::PublicFetch.public_url?(row[:link]) }
    end

    def record_images(images)
      return [] if @references.size + images.size > WebSearch::MAX_IMAGE_REFERENCES
      images.map do |image|
        id = "ref-#{@references.size + 1}"
        @references[id] = image
        id
      end
    end

    def parallel?(calls)
      calls.size > 1 && Settings.chat_gpt.fetch('parallel_reads', true) && calls.all? do |call|
        name, args = call.values_at(:name, :input)
        %w[google_search fetch_page weather].include?(name) && allowed?(name, args) &&
          Agent::ToolRegistry.find(name).parallel_key&.call(args) && !args.key?('routing')
      end
    end

    def parallel(calls)
      @checkpoint.call
      jobs = calls.map do |call|
        name = call[:name]
        @metrics[:dispatched][name] += 1
        Agent::ParallelReads::Job.new(call[:id], name, call[:input], Agent::ToolRegistry.find(name).handler)
      end
      results = Agent::ParallelReads.run(jobs, progress: @options[:progress])
      jobs.map do |job|
        result = results.fetch(job.id)
        if result.evidence && !result.failed
          job.name == 'fetch_page' ? @sources.record(:web, *result.evidence) : record_links(*result.evidence)
        end
        result.text.first(Execution::MAX_RESULT)
      end
    end
  end
end
