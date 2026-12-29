require_relative 'agent/turn'
require_relative 'agent/tool_registry'
require_relative 'agent_v2/route'
require_relative 'agent_v2/context'
require_relative 'agent_v2/routing'
require_relative 'agent_v2/conversation'
require_relative 'agent_v2/tools'
require_relative 'agent_v2/memory'
require_relative 'agent_v2/skills'
require_relative 'agent_v2/telegram'

module AgentV2
  class Engine < Agent::Turn
    include Context
    include Routing

    MAX_CALLS = 32

    def initialize(**options)
      super(**options, report_errors: false)
      @conversation = Conversation.new(@api_type)
      @memory = Memory.new(@chat_id, @fact_lookup_refs)
      @excluded_tools |= Memory::LOOKUPS if @memory.restricted?(@tool_ctx)
      @remaining = MAX_CALLS
    end

    def run_inner
      select_route
      prepared = prepare_turn
      return prepared unless prepared.is_a?(Prepared)

      messages, prompt, definitions = prepared.deconstruct
      @schema_chars = definitions.to_json.length
      (MAX_ITERATIONS + 3).times do |index|
        if index >= MAX_ITERATIONS
          return Agent::ReadDependencies::UNAVAILABLE if unverified_single_edit?
          break if @pending_prerequisites.empty?
        end
        break if @remaining.zero?
        @turn_iterations = index + 1
        @statistic_search_this_iteration = false
        @statistic_discovery_rows = nil
        definitions = available_tools(definitions, messages)
        @catalog = Tools.new(definitions)
        return stale_answer unless @memory.current?

        raw = request_model(messages, prompt, definitions, live_answer: true)
        return unavailable unless raw.is_a?(Hash)
        if !@draft.generate_image_called && image_request_unanswered? && image_refused?(raw)
          return finalize_output('Модель отклонила запрос на изображение.', messages: messages,
                                 system_prompt: prompt, tools: definitions, iteration: index + 1,
                                 raw: raw, correction_allowed: false)
        end
        reply = @conversation.decode(raw)
        outcome = if reply.calls.empty?
          review_draft(raw, messages, prompt, definitions, index)
        else
          dispatch_batch(reply, raw, messages, index)
        end
        break if outcome == :finalize
        return outcome unless outcome == :retry
      end
      finish_without_tools(messages, prompt, definitions)
    rescue Conversation::Invalid
      alog :warn, 'agent_v2 rejected invalid provider batch'
      unavailable
    end

    private

    def image_refused?(raw)
      image_provider_refusal?(raw, extract_stop_reason(raw))
    rescue TypeError
      raise Conversation::Invalid
    end

    # A streamed preview cannot be withdrawn if the underlying fact changes.
    def live_answer_allowed?
      @fact_lookup_refs.empty? && super
    end

    def tool_definitions
      status_only = status_only_request?
      definitions = super.reject do |definition|
        name = Tools.tool_name(definition)
        name == 'cancel_task' || (status_only && name != 'task_status')
      end
      if @tools_enabled && @user_initiated && !local_search_only? && !status_only && !@excluded_tools.include?('load_skill')
        definitions << Skills.definition(@conversation)
      end
      if @route_source == 'fallback'
        definitions.each do |definition|
          tool = definition[:function] || definition
          key = definition[:function] ? :parameters : :input_schema
          tool[key] = Tools.signature(tool.fetch(key))
        end
      elsif @route && !@route.domains.include?('image')
        search = definitions.find { |definition| Tools.tool_name(definition) == 'google_search' }
        if search
          schema = search[:input_schema] || search.dig(:function, :parameters)
          schema[:properties]['media_type'] = { type: 'string', enum: ['text'] }
        end
      end
      @catalog = Tools.new(definitions)
      definitions
    end

    def dispatch_batch(reply, raw, messages, index)
      calls = reply.calls
      raise Conversation::Invalid if calls.length > @remaining
      @remaining -= calls.length
      messages << reply.assistant
      start = messages.length
      bind_status_target(calls)
      # A denied lookup must not change the privacy scope of a later search.
      accepted = calls.reject { |call| @catalog.reject_reason(call[:name], call[:input]) }
      begin_batch(accepted)
      if accepted.size == calls.size && (parallel_read_batch?(calls) || (calls.one? && inline_recall_call?(calls.first)))
        append_parallel_reads(messages, calls)
      else
        receipt = dispatch_ordered(calls, messages, index)
        return receipt if receipt
      end
      @conversation.group_results(messages, start)
      unless @tools_enabled
        append_user_nudge(messages, 'Инструменты недоступны в этом служебном ходе. Ответь только текстом или (skip).')
      end
      finish_batch(calls, raw, messages) || :retry
    end

    def dispatch_ordered(calls, messages, index)
      reads, actions, duplicate = ordered_reads(calls, index)
      (reads + actions).each do |call|
        if inline_recall_call?(call)
          append_parallel_reads(messages, [call])
          next
        end
        name, args = call.values_at(:name, :input)
        @draft.generate_image_called = true if name == 'generate_image'
        result = execute_tool(name, args, same_batch: actions.include?(call))
        if name == 'knowledge_search' && @draft.sqlite_evidence.size < 3
          @draft.sqlite_evidence << result.to_s[0, 4000]
        end
        messages << build_tool_result_message(call.fetch(:id), result)
        if duplicate && name == 'hindsight_recall'
          receipt = simple_memory_receipt(@draft.memory_reads_only)
          return receipt if receipt
        end
      end
      nil
    end

    # Applies to model proposals, direct retries and parallel jobs alike.
    def check_availability(call, inline:)
      return super unless @catalog && @tools_enabled

      name, input = call.name, call.input
      if defined?(SunoClient) && %w[compose_song cover_audio add_vocals].include?(name) && input['model'].is_a?(String)
        input = input.merge('model' => SunoClient.match_model(input['model']) || input['model'])
        call.input = input
      end
      if (error = @catalog.reject_reason(name, input))
        if name == 'generate_image'
          return @compound_image_acknowledgement if @compound_image_acknowledgement
          denial = image_input_error(input)
          return denial if denial
        end
        tool = Agent::ToolRegistry.find(name)
        message = if tool&.admin_only && @user.role != 'admin'
          'Ошибка: недостаточно прав'
        elsif !tool && name != 'load_skill'
          'Ошибка: неизвестный инструмент'
        end
        return JSON.generate({ status: error, source: "tool.#{name}", message: message }.compact)
      end
      if name == 'load_skill'
        @turn_tool_calls += 1
        record_tool_dispatch(name, input) if @turn_metrics_active
        return Skills.load(input).to_json
      end
      if name == 'task_status' && (id = task_status_request_args&.dig('task_id')) && input['task_id'] != id
        return JSON.generate(status: 'invalid_target')
      end
      return Memory::STALE unless @memory.current?

      super
    end

    def integrity_violation?(text)
      return true if text.to_s.match?(/<\/?analysis\b|\bload_skill\s*\(|"(?:action_status|task_id|input_schema)"\s*:/i)
      return true if @user_initiated && !@shared_job_status && text.to_s.strip == '(skip)'

      super
    end

    def append_trusted_task_ids(text)
      return text if @last_status_display && @last_action_tool == 'task_status' && !status_only_request?

      super
    end

    def discard_stale_recall(result)
      @memory.current? ? super : stale_answer
    end

    def stale_answer
      [Memory::STALE, deterministic_action_fallback(include_unverified: false), *@compound_image_receipts].compact.uniq.join("\n\n")
    end

    def unavailable
      return '' unless @user_initiated
      return 'Модель не ответила. Поиск не выполнен.' if @turn_iterations == 1 && public_nickname_web?

      deterministic_status_fallback || deterministic_action_fallback ||
        (factual_search_required? && !search_evidence_complete? ? unverified_search_reply : SAFE_FAILURE_REPLY)
    end
  end
end
