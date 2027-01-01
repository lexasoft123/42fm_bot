require_relative 'agent/turn'
require_relative 'gpt_first_answer'
require_relative 'agent/tool_registry'
require_relative 'agent_v2/route'
require_relative 'agent_v2/context'
require_relative 'agent_v2/routing'
require_relative 'agent_v2/conversation'
require_relative 'agent_v2/tools'
require_relative 'agent_v2/discovery'
require_relative 'agent_v2/memory'
require_relative 'agent_v2/skills'
require_relative 'agent_v2/telegram'
require_relative 'agent_v2/media_queue'
require_relative 'agent_v2/cover_revision'

module AgentV2
  class Engine < Agent::Turn
    include Context
    include Routing

    MAX_CALLS = 32

    def initialize(wakeup: nil, **options)
      super(**options, report_errors: false)
      @wakeup = wakeup
      if wakeup
        @excluded_tools |= Agent::ToolRegistry.tools.filter_map do |tool|
          tool.name unless %i[read external_read].include?(tool.effect)
        end
        @tool_ctx[:request_date] = wakeup.params_hash['request_date']
      elsif @user_initiated && @message_id.to_i.positive? && @requester_uid.to_i.positive? &&
            @requester_uid == @user.uid
        @request_options = options
        @wakeup_options = options unless @excluded_tools.include?(Wakeup::NAME)
      end
      @conversation = Conversation.new(@api_type)
      @memory = Memory.new(@chat_id, @fact_lookup_refs)
      if @user_initiated && !@wakeup
        @first_answer = GptFirstAnswer.new do
          interrupt_for_correction!
          next false unless @memory.current?
          @turn_llm_calls += 1
        end
      end
      @excluded_tools |= Memory::LOOKUPS if @memory.restricted?(@tool_ctx)
      @remaining = MAX_CALLS
    end

    def run_inner
      select_route
      return PROOF_CLARIFICATION if @route&.continue_question && !@previous_question && !proof_subject
      @tool_ctx[:cover_revision] = @cover_revision if @cover_revision && !@excluded_tools.include?('cover_audio')
      if @route&.domains&.include?('cover_revision') || (@cover_revision && @route&.selected&.include?('cover_audio'))
        return 'Ответь на свой готовый кавер или укажи номер его задачи.' unless @cover_revision
        return @cover_revision.offer unless @cover_revision.requested?
      end
      prepared = prepare_turn
      return prepared unless prepared.is_a?(Prepared)

      messages, prompt, definitions = prepared.deconstruct
      @schema_chars = 0
      index = 0
      while index < MAX_ITERATIONS + 3
        if index >= MAX_ITERATIONS
          return Agent::ReadDependencies::UNAVAILABLE if unverified_single_edit?
          break if @pending_prerequisites.empty?
        end
        break if @remaining.zero?
        @turn_iterations = index + 1
        @statistic_search_this_iteration = false
        @statistic_discovery_rows = nil
        definitions = available_tools(@discovery.definitions, messages)
        @schema_chars = [@schema_chars, definitions.to_json.length].max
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
        if reply.calls.any? { |call| call[:name] == Wakeup::NAME } &&
           !(reply.calls.one? && @discovery.pending?(Wakeup::NAME))
          return schedule_wakeup(reply.calls)
        end
        if reply.calls.any? { |call| call[:name] == Discovery::NAME }
          raise Conversation::Invalid if @discovery.rounds >= Discovery::MAX_ROUNDS
          discover_tools(reply, messages)
          next
        end
        outcome = if reply.calls.empty?
          review_draft(raw, messages, prompt, definitions, index)
        else
          dispatch_batch(reply, raw, messages, index)
        end
        break if outcome == :finalize
        return outcome unless outcome == :retry
        index += 1
      end
      finish_without_tools(messages, prompt, definitions)
    rescue Conversation::Invalid
      alog :warn, 'agent_v2 rejected invalid provider batch'
      unavailable
    end

    private

    def schedule_wakeup(calls)
      return unavailable unless calls.one? && @wakeup_options && @memory.current?

      input = calls.first.fetch(:input)
      @attempted_tools[Wakeup::NAME] += 1
      return unavailable if @catalog.reject_reason(Wakeup::NAME, input)
      interrupt_for_correction!
      @first_answer&.action!
      task = Wakeup.schedule(@wakeup_options, input)
      return 'Не удалось поставить таймер.' unless task&.run_at

      @turn_tool_calls += 1
      record_tool_dispatch(Wakeup::NAME, input)
      "Таймер установлен. Вернусь к запросу через #{[(task.run_at - Time.now).ceil, 1].max} сек."
    end

    def invoke_handler(call)
      @first_answer&.action! unless %i[read external_read].include?(call.tool.effect) &&
        (call.name != 'google_search' || %w[text reference].include?(call.input['media_type']))
      return super unless @request_options && call.tool.effect == :paid

      queue = MediaQueue.new(@request_options, call.scope)
      call.context = call.context.merge(media_queue: queue)
      result = super
      task = queue.task
      return result unless task
      if task.run_at && task.status == 'pending'
        receipt = MediaQueue.receipt(task)
        @delay_receipt = receipt if call.scope.one? && !call.route.also_reply
        return Agent::ToolResult.action(status: :queued, action: call.name, task_id: task.id,
          task_type: task.task_type, phase: :queued, delivery: :pending, user_text: receipt, display_text: receipt)
      end
      return Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(task)]) unless task.previously_new_record?

      result
    rescue MediaQueue::Rejected
      Agent::ToolResult.action(status: :failed, action: call.name,
        user_text: 'Лимит исчерпан. Не удалось подтвердить отложенный запуск.')
    end

    def image_refused?(raw)
      image_provider_refusal?(raw, extract_stop_reason(raw))
    rescue TypeError
      raise Conversation::Invalid
    end

    # A streamed preview cannot be withdrawn if the underlying fact changes.
    def live_answer_allowed?
      @fact_lookup_refs.empty? && super
    end

    def eligible_tools
      return {} unless @tools_enabled

      tools = Agent::ToolRegistry.available_for(user_role: @user.role, exclude_names: tool_exclusions).index_by(&:name)
      return tools.slice('task_status') if status_only_request?

      tools.delete('cancel_task')
      tools[Wakeup::NAME] = Wakeup if @wakeup_options && !local_search_only? && !personal_event_context?
      tools['load_skill'] = Skills if @user_initiated && !local_search_only? && !@excluded_tools.include?('load_skill')
      tools
    end

    def tool_definitions
      allowed = eligible_tools
      @discovery = Discovery.new(@conversation, allowed.keys, @route&.selected || []) do |name|
        if %w[load_skill schedule_wakeup].include?(name)
          allowed.fetch(name).definition(@conversation)
        else
          definition = Agent::ToolRegistry.definition_for(allowed.fetch(name), api_type: @api_type)
          if name == 'cover_audio' && @tool_ctx[:cover_revision]
            schema = definition[:input_schema] || definition.dig(:function, :parameters)
            schema[:properties]['replace_fields'] = { type: 'array', items: { type: 'string', enum: CoverRevision::REPLACEABLE },
              description: 'Только поля, которые пользователь прямо попросил поменять. Остальные наследуются.' }
          end
          if name == 'google_search' && (@wakeup || !@user_initiated || (@route && !@route.domains.include?('image')))
            schema = definition[:input_schema] || definition.dig(:function, :parameters)
            schema[:properties]['media_type'][:enum] = ['text']
          end
          definition
        end
      end
      definitions = @discovery.definitions
      @catalog = Tools.new(definitions)
      definitions
    end

    # Discovery and execution never share a batch or grant authority to one another.
    def discover_tools(reply, messages)
      raise Conversation::Invalid if reply.calls.length > @remaining

      @remaining -= reply.calls.length
      result = @discovery.select(reply.calls, @catalog).to_json
      messages << reply.assistant
      start = messages.length
      reply.calls.each { |call| messages << build_tool_result_message(call.fetch(:id), result) }
      @conversation.group_results(messages, start)
    end

    def dispatch_batch(reply, raw, messages, index)
      @delay_receipt = nil
      calls = reply.calls
      raise Conversation::Invalid if calls.length > @remaining
      @remaining -= calls.length
      messages << reply.assistant
      start = messages.length
      # Refused proposals cannot bind targets, mark actions tried or change later search privacy.
      calls, denied = calls.partition { |call| @catalog.offered?(call[:name]) }
      denied.each do |call|
        result = execute_tool(call[:name], call[:input])
        messages << build_tool_result_message(call.fetch(:id), result)
      end
      bind_status_target(calls)
      accepted = calls.reject { |call| @catalog.reject_reason(call[:name], call[:input]) }
      begin_batch(accepted)
      if accepted.size == calls.size && (parallel_read_batch?(calls) || (calls.one? && inline_recall_call?(calls.first)))
        append_parallel_reads(messages, calls)
      else
        receipt = dispatch_ordered(calls, messages, index)
        return receipt if receipt
      end
      @conversation.group_results(messages, start)
      return @delay_receipt if @delay_receipt && calls.one? && request_clauses.one? && !compound_image_reply?
      unless @tools_enabled
        append_user_nudge(messages, 'Инструменты недоступны в этом служебном ходе. Ответь только текстом или (skip).')
      end
      finish_batch(calls, raw, messages) || :retry
    end

    def dispatch_ordered(calls, messages, index)
      reads, actions, duplicate = ordered_reads(calls, index)
      (reads + actions).each do |call|
        if inline_recall_call?(call) && !@catalog.reject_reason(call[:name], call[:input])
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
      if (@wakeup || !@user_initiated) && name == 'google_search' && input['media_type'] != 'text'
        return JSON.generate(status: 'denied')
      end
      if defined?(SunoClient) && %w[compose_song cover_audio add_vocals].include?(name) && input['model'].is_a?(String)
        input = input.merge('model' => SunoClient.match_model(input['model']) || input['model'])
        call.input = input
      end
      # Native reads and explicit user-request recovery validate privately.
      # Their schemas do not become callable by the model.
      catalog = call.native ? Tools.new([@discovery.definition(name)].compact) : @catalog
      if (error = catalog.reject_reason(name, input))
        if name == 'generate_image' && !@discovery.pending?(name)
          return @compound_image_acknowledgement if @compound_image_acknowledgement
          denial = image_input_error(input)
          return denial if denial
        end
        tool = Agent::ToolRegistry.find(name)
        message = if @discovery.pending?(name)
          'Сначала выбери инструмент через load_tools.'
        elsif tool&.admin_only && @user.role != 'admin'
          'Ошибка: недостаточно прав'
        elsif !tool && !%w[load_skill schedule_wakeup].include?(name)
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
      if name == 'task_status' && @user_initiated && !input['task_id'] && !task_status_request_args &&
         !status_request_prose(routing_text).match?(STATUS_LIST_REQUEST)
        return JSON.generate(status: 'missing_target', message: 'Не запрошен список задач. Не приписывай этому запросу чужие задания.')
      end
      return Memory::STALE unless @memory.current?

      super
    end

    STATUS_LIST_REQUEST = /\A(?:
      статус|status|очередь|
      (?:(?:где|покажи|проверь)\s+)?(?:мои\s+)?задачи|
      где\s+(?:мо[ияйё]\s+)?(?:картинк[аи]|изображени[ея]|видео|песн[ия]|треки?|каверы?|аудио|обложк[аи])|
      (?:(?:show|list|check)\s+)?(?:my\s+)?(?:tasks|jobs)|
      where\s+are\s+(?:my\s+)?(?:tasks|jobs|images|videos|songs|tracks)
    )[?!.\s]*\z/ix

    # Only the scheduler returns a timer receipt. Model drafts have no such authority.
    TIMER_CLAIM = /
      (?:таймер|будильник)\s+(?:установлен|поставлен)|(?:поставил|установил)а?\s+(?:таймер|будильник)|
      (?:напомню|перезапущу|повторю|вернусь)\s+(?:позже|через\s+(?:\d+|минуту|час))|
      через\s+(?:\d+\s+\p{L}+|минуту|час)\s+(?:напомню|перезапущу|повторю|вернусь)|
      как\s+(?:только|появится|подключится)[^.!?]{0,80}(?:запущу|перезапущу|повторю)|
      \btimer\s+(?:set|scheduled)\b
    /ix

    def integrity_violation?(text)
      return true if text.to_s.match?(TIMER_CLAIM)
      return true if text.to_s.match?(/<\/?analysis\b|\b(?:load_skill|load_tools|schedule_wakeup)\s*\(|"(?:action_status|task_id|input_schema)"\s*:/i)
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
