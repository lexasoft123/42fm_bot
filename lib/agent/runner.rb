require_relative 'turn'

module Agent
  # Legacy orchestration. The V2 engine has its own provider and dispatch loop.
  class Runner < Turn
    def run_inner
      prepared = prepare_turn
      return prepared unless prepared.is_a?(Prepared)

      messages, system_prompt, tools = prepared.deconstruct
      (MAX_ITERATIONS + 3).times do |i|
        # If a late prerequisite check asked for sources, allow discovery, opening a page
        # and a fresh action proposal before the no-tool finalizer.
        return ReadDependencies::UNAVAILABLE if i >= MAX_ITERATIONS && unverified_single_edit?
        break if i >= MAX_ITERATIONS && @pending_prerequisites.empty?
        @turn_iterations = i + 1
        @statistic_search_this_iteration = false
        @statistic_discovery_rows = nil
        iter_t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        tools = available_tools(tools, messages)
        raw = request_model(messages, system_prompt, tools, live_answer: true)
        unless raw
          return '' unless @user_initiated
          return 'Модель не ответила. Поиск не выполнен.' if i.zero? && public_nickname_web?
          return deterministic_status_fallback || deterministic_action_fallback ||
            (factual_search_required? && !search_evidence_complete? ? unverified_search_reply : SAFE_FAILURE_REPLY)
        end

        stop       = extract_stop_reason(raw)
        tool_calls = extract_tool_calls(raw)
        iter_ms    = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - iter_t0) * 1000).round
        alog :warn, "slow iteration #{i + 1}: took=#{iter_ms}ms (threshold #{SLOW_ITERATION_MS}ms)" if iter_ms > SLOW_ITERATION_MS
        if !@draft.generate_image_called && image_provider_refusal?(raw, stop) && image_request_unanswered?
          return finalize_output('Модель отклонила запрос на изображение.', messages: messages,
                                 system_prompt: system_prompt, tools: tools, iteration: i + 1,
                                 raw: raw, correction_allowed: false)
        end

        if tool_calls.empty?
          outcome = review_draft(raw, messages, system_prompt, tools, i)
          next if outcome == :retry
          return outcome
        end

        bind_status_target(tool_calls)
        # `tools: []` is advisory at the provider boundary: a malformed or
        # prompt-injected response can still contain fabricated tool calls.
        # Runtime-error turns require a hard execution boundary, so answer each
        # call with a disabled result and let the model produce plain text.
        unless @tools_enabled
          alog :warn, "blocked #{tool_calls.length} provider-supplied tool call(s) while tools are disabled"
          messages << build_assistant_message(raw)
          tool_calls.each do |tc|
            result = JSON.generate(status: 'error', source: "tool.#{tc[:name]}",
                                   message: 'tools are disabled for this turn')
            messages << build_tool_result_message(tc[:id], result)
          end
          append_user_nudge(messages, 'Инструменты недоступны в этом служебном ходе. Ответь только текстом или (skip).')
          next
        end

        alog :info, "iteration #{i + 1} [stop=#{stop} took=#{iter_ms}ms]: #{tool_calls.map { |t| t[:name] }.join(', ')}"
        messages << build_assistant_message(raw)
        begin_batch(tool_calls)
        if parallel_read_batch?(tool_calls) || (tool_calls.one? && inline_recall_call?(tool_calls.first))
          append_parallel_reads(messages, tool_calls)
          next
        end
        reads, others, duplicate_lookup = ordered_reads(tool_calls, i)
        (reads + others).each do |tc|
          if inline_recall_call?(tc)
            append_parallel_reads(messages, [tc])
            next
          end
          @draft.generate_image_called = true if tc[:name] == 'generate_image'
          tool_t0  = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result   = execute_tool(tc[:name], tc[:input], same_batch: !reads.include?(tc))
          @draft.sqlite_evidence << result.to_s[0, 4000] if tc[:name] == 'knowledge_search' && @draft.sqlite_evidence.size < 3
          tool_ms  = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - tool_t0) * 1000).round
          alog :info, "  #{tc[:name]} took=#{tool_ms}ms result_chars=#{result.length}"
          messages << build_tool_result_message(tc[:id], result)
          if duplicate_lookup && tc[:name] == 'hindsight_recall' && (receipt = simple_memory_receipt(@draft.memory_reads_only))
            return receipt
          end
        end

        result = finish_batch(tool_calls, raw, messages)
        break if result == :finalize
        return result if result
      end

      finish_without_tools(messages, system_prompt, tools)
    end
  end
end
