module AgentV2
  module Routing
    private

    def turn_route
      @route ? @route.domains.join('+') : super
    end

    def select_route
      return unless @user_initiated && @tools_enabled
      return if local_search_only? || personal_event_context? || @personal_event_unresolved
      if @request_options && !@excluded_tools.include?('cover_audio') && !status_only_request?
        @cover_revision = CoverRevision.lookup(@request_options)
      end
      if @cover_revision&.confirmation_id
        @route = Route.new(['cover_revision'], ['cover_audio'])
        @route_source = 'policy'
      elsif status_only_request?
        @route = Route.new(['status'])
        @route_source = 'policy'
      elsif Settings.chat_gpt.dig('settings', 'agent_router')
        interrupt_for_correction!
        @turn_llm_calls += 1
        attachments = { photo: @photo_source_present, audio: !!@audio, video: @tool_ctx[:video_references].any? }
        attachments[:completed_cover] = @cover_revision.job.id if @cover_revision
        @route = Route.choose(@text, reply: proof_reply, attachments: attachments,
                              chat_id: @chat_id, user_uid: @user.uid, available: eligible_tools.keys)
        @route_source = @route ? 'model' : 'fallback'
        interrupt_for_correction!
      end
      return unless @route

      # Existing turn policies can require a capability even when the
      # classifier misses it. Sender, role and topic exclusions still win.
      domains = @route.domains.dup
      domains << 'status' if task_status_request_args
      domains << 'image' if photo_lookup_requested? || image_request_unanswered? || @history_photo_request
      domains << 'vision' if image_content_question? || visual_inspection_request?
      domains << 'video' if @history_video_request
      domains << 'page' if pending_direct_page
      domains << 'web' if proof_followup? || routing_text.match?(Agent::Turn::EXPLICIT_RESEARCH) ||
                          medical_factual_request? || (factual_search_required? && !domains.include?('memory'))
      domains.delete('web') if @direct_answer_requested || supplied_text_for_explanation?
      domains << 'chat' if domains.empty?
      @implicit_web = domains.include?('web') && !factual_search_required?
      @route = Route.new(domains.uniq, @route.selected)
      allowed = @route.tools
      @excluded_tools |= (Agent::ToolRegistry.tools.map(&:name) + ['load_skill']) - allowed
      @compound_recall = true if domains.include?('memory') && allowed.include?('google_search')
    end

    # Keep explicit search, medical and local evidence contracts intact. The
    # search tool already resolves a proof follow-up to the cited claim.
    def factual_clauses_for_evidence
      return [] if @route&.domains == ['memory'] && !medical_factual_request? && !routing_text.match?(Agent::Turn::EXPLICIT_RESEARCH)
      return super unless @implicit_web
      return [proof_subject].compact if proof_followup?

      # Mixed questions have a private part. Only the validated, actually
      # dispatched public fragment is eligible for external verification.
      return @text_search_queries.presence || [@text] if @compound_recall

      @implicit_needs ||= split_request_clauses(routing_text).flat_map do |clause|
        quoted_passages(clause.gsub(/„([^“]+)“/, '«\1»')).presence || [clause]
      end
    end

    # Resolve a pronoun only against the scoped reply. A query rewrite must
    # never silently remove any named subject from the original question.
    def search_subject(clause, query_words, normalize)
      terms = super
      return terms unless @implicit_web && clause.match?(Agent::Turn::SUBJECT_PRONOUN) && (parent = proof_reply)

      source = normalize.call(parent['quote'].presence || parent['msg'])
      resolved = source.select { |term| query_words.any? { |word| entity_token_match?(term, word) } }
      return terms if resolved.empty?

      terms.reject { |term| term.match?(Agent::Turn::SUBJECT_PRONOUN) } | resolved
    end
  end
end
