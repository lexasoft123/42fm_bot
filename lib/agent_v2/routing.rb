require_relative '../web_search/public_fetch'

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
        @linked_question = linked_question
        @route = Route.choose(@text, reply: proof_reply, previous_question: @linked_question&.first(1200), attachments: attachments,
                              chat_id: @chat_id, user_uid: @user.uid, available: eligible_tools.keys)
        @previous_question = @linked_question if @route&.continue_question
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
      @route = @route.with(domains: domains.uniq)
      allowed = @route.tools
      @excluded_tools |= (Agent::ToolRegistry.tools.map(&:name) + ['load_skill']) - allowed
      @compound_recall = true if domains.include?('memory') && allowed.include?('google_search')
    end

    # Keep discovered URLs for fetch_page authorization. Paid prerequisites use opened pages separately.
    def record_text_search(_query, results, discovery: false)
      @search_result_urls |= Array(results).filter_map { |row| row[:link] if WebSearch::PublicFetch.public_url?(row[:link]) }
      @text_search_evidence = @search_result_urls.any?
    end

    def model_web_answer?
      @text_search_count.to_i.positive? || @search_result_urls.any?
    end

    def search_outcome
      return super if @text_search_count.zero? && @pages_attempted.empty?

      @search_result_urls.any? ? 'results' : 'no_results'
    end

    # Keep explicit search, medical and local evidence contracts intact. The
    # search tool already resolves a proof follow-up to the cited claim.
    def factual_clauses_for_evidence
      return [] if @route&.domains == ['memory'] && !medical_factual_request? && !routing_text.match?(Agent::Turn::EXPLICIT_RESEARCH)
      return [@previous_question] if @previous_question
      return super unless @implicit_web || (@route_source == 'fallback' && @text_search_count.to_i.positive?)
      return [proof_subject].compact if proof_followup?

      # Mixed questions have a private part. Only the validated, actually
      # dispatched public fragment belongs in the search request.
      return @text_search_queries.presence || [@text] if @compound_recall

      split_request_clauses(routing_text)
    end

    # A linked question provides context, never tool arguments or authority.
    def linked_question
      reply = proof_reply
      return unless reply && reply['role'] == 'bot' && reply['reply_to'] && !reply['fwd'] && !reply['quote']
      return if proof_subject || @local_chat_lookup || @public_nickname_search

      parent = Agent::ToolRouting.linked_replies(@tool_ctx)[1]
      return unless parent && parent['role'] == 'user' && !parent['fwd'] && parent['msg'].present?
      return if parent['msg'].match?(Agent::Turn::PRIVATE_PROOF_SUBJECT) || reply['msg'].to_s.match?(Agent::Turn::PRIVATE_PROOF_SUBJECT)

      parent['msg']
    end

    def proof_followup?
      !@previous_question && super
    end
  end
end
