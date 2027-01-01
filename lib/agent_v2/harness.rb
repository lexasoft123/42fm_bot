require_relative '../agent/tool_registry'
require_relative '../gpt_first_answer'
require_relative '../agent/tool_result'
require_relative '../agent/telegram_delivery'
require_relative '../agent/parallel_reads'
require_relative '../agent/error_reporter'
require_relative '../hindsight_memory'
require_relative 'conversation'
require_relative 'tools'
require_relative 'discovery'
require_relative 'skills'
require_relative 'memory'
require_relative 'media_queue'
require_relative 'telegram'
require_relative 'cover_revision'
require_relative 'harness_context'
require_relative 'execution'

module AgentV2
  # The provider decides when to answer. Only validated tool calls can execute.
  class Harness
    include HarnessContext
    include Agent::TelegramDelivery

    MAX_REQUESTS = 12
    MAX_CALLS = 32
    FAILURE = 'Не удалось получить ответ модели. Попробуй ещё раз.'.freeze

    attr_reader :last_turn_metrics

    def initialize(**options)
      @options = options.merge(engine: 'harness')
      @chat_id, @message_id, @user, @progress, @wakeup = options.values_at(:chat_id, :message_id, :user, :progress, :wakeup)
      @user_initiated = options.fetch(:user_initiated, true)
      @personality = Settings.chat_gpt['harness_personality'] if @user_initiated
      @context = reply_chain || []
      @fact_search_rounds = 0
      vision = Settings.chat_gpt&.dig('settings', 'agent_vision')
      @setting = vision && (options[:image] || options[:visual_preview]) ? 'agent_vision' : 'agent'
      @api_type = GptMaster.resolve_setting(@setting).fetch(:api_type)
      @conversation = Conversation.new(@api_type)
      @ctx = options.slice(:chat_id, :message_id, :reply_to_message_id, :forum_thread_id, :forum_chat,
        :private_chat, :photo_source_present, :photo_source_message_id, :audio, :image, :radio, :user,
        :api, :original_request_text, :memory_question, :video_references).merge(
          harness: true, request_text: options.fetch(:text), user_initiated: @user_initiated,
          audio_source: options.dig(:audio, :source), request_date: @wakeup&.params_hash&.fetch('request_date', nil),
          can_view_image: !!vision && GptMaster.resolve_setting('agent_vision')[:api_type] == @api_type)
      @ctx[:original_request_text] ||= @ctx[:request_text]
      @ctx[:forum_chat] = true if @ctx[:private_chat]
      @ctx[:image_prompt_context] = @context.to_json
      if options[:telegram_job_status]
        @ctx[:telegram_job_status] = -> { prepare_telegram_job_status(options.dig(:telegram_job_status, :thread_id)) }
      end
      @metrics = { event: 'agent_turn', engine: self.class.name, origin: @message_id, llm_calls: 0,
        attempted: Hash.new(0), dispatched: Hash.new(0), denied: Hash.new(0), corrections: 0, schema_chars: 0 }
      if @user_initiated && !@wakeup
        @first_answer = GptFirstAnswer.new do
          checkpoint
          next false unless @execution.current? && @metrics[:llm_calls] < MAX_REQUESTS
          @metrics[:llm_calls] += 1
        end
      end
      @execution = Execution.new(@options, @ctx, @metrics, method(:checkpoint), @first_answer)
      @execution.private_input = private_context?
      @remaining = MAX_CALLS
    end

    def run
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if @execution.invalid_confirmation?
        @metrics[:status] = 'invalid_confirmation'
        return 'Не удалось подтвердить правку. Ответь на свой готовый кавер с замечаниями.'
      end
      @progress.open_corrections if @progress.respond_to?(:open_corrections)
      answer = nil
      updates = []
      loop do
        answer = catch(:telegram_answer_corrected) { respond(updates) }
        changes = @progress.finish_corrections if @progress.respond_to?(:finish_corrections)
        break if !changes || changes.empty?

        updates.concat(changes)
        @metrics[:corrections] += changes.size
        @execution.revise!(updates.last)
      end
      finish(answer)
    rescue Conversation::Invalid, JSON::ParserError, GptMaster::RefusalError, GptMaster::BalanceError => e
      @metrics[:error] = e.class.name
      finish(nil)
    ensure
      @metrics[:took_ms] = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      @metrics[:selected_tools] = @discovery&.selected
      @metrics[:discovery_rounds] = @discovery&.rounds
      @metrics[:route] = @metrics[:dispatched].keys.first || 'chat'
      @last_turn_metrics = @metrics
      LOGGER.info "[chat=#{@chat_id}] [AGENT] METRIC #{@metrics.to_json}" if defined?(LOGGER)
    end

    private

    def checkpoint
      @progress.checkpoint! if @progress.respond_to?(:checkpoint!)
      throw :telegram_answer_corrected if @progress.respond_to?(:correction_pending?) && @progress.correction_pending?
    end

    def respond(updates)
      messages, system = initial_messages
      if updates.any?
        executed = [*@execution.receipts.values, @execution.timer_notice].compact
        messages << { role: 'user', content: JSON.generate(corrections: updates, executed: executed) }
        system << "Последние corrections уточняют исходный запрос. Учти выполненные действия. Для новых действий нужен отдельный запрос.\n"
      end
      @metrics[:context_chars] = { system: system.size, user: messages.to_json.size }
      @discovery = @execution.discovery(@conversation, @api_type)
      while @metrics[:llm_calls] < MAX_REQUESTS
        checkpoint
        return Memory::STALE unless @execution.current?
        definitions = @remaining.positive? ? @discovery.definitions : []
        if !@user_initiated && @options.fetch(:tools_enabled, true) && @remaining.positive?
          definitions << @conversation.definition('dismiss_event', 'Заверши служебное событие без отправки сообщения.',
            { type: 'object', properties: {}, additionalProperties: false })
        end
        catalog = Tools.new(definitions)
        @metrics[:schema_chars] = [@metrics[:schema_chars], definitions.to_json.size].max
        @metrics[:llm_calls] += 1
        gpt = GptMaster.new(messages, setting: @setting, system_prompt: system, chat_id: @chat_id,
          user_uid: @user&.uid, purpose: 'agent', debug_dump: true, report_errors: false, first_answer: @first_answer)
        request = -> { gpt.call_raw(tools: definitions, progress: @progress) }
        raw = @progress.respond_to?(:during_provider_request) ? @progress.during_provider_request(&request) : request.call
        checkpoint
        return unless raw
        reply = @conversation.decode(raw)
        return reply.text if reply.calls.empty?
        raise Conversation::Invalid if reply.calls.size > @remaining
        @remaining -= reply.calls.size
        if reply.calls.one? && reply.calls.first[:name] == 'dismiss_event' &&
           !catalog.reject_reason('dismiss_event', reply.calls.first[:input])
          @metrics[:status] = 'silent'
          return ''
        end
        messages << reply.assistant
        results = execute(reply.calls, catalog)
        start = messages.length
        reply.calls.zip(results).each do |call, result|
          messages << @conversation.tool_result(call[:id], result)
        end
        @conversation.group_results(messages, start)
        inject_images(messages, @execution.images.shift(@execution.images.length)) if @execution.images.any?
      end
      nil
    end

    def execute(calls, catalog)
      @execution.record_attempts(calls, catalog)
      if calls.any? { |call| call[:name] == Discovery::NAME }
        raise Conversation::Invalid if @discovery.rounds >= Discovery::MAX_ROUNDS
        return Array.new(calls.size, @discovery.select(calls, catalog).to_json)
      end
      @execution.batch(calls, catalog)
    end

    def linked_job_status
      target = @options[:reply_to_message_id]
      return unless @user_initiated && target.is_a?(Integer) && target.positive?

      card = TelegramJobStatus.find_by(chat_id: @chat_id, message_id: target,
        message_thread_id: @options[:forum_thread_id])
      return unless card

      jobs = card.jobs.select(*Agent::TaskStatus::SAFE_COLUMNS, BackgroundTask::IMAGE_FAILURE_REASON).order(:id)
      jobs.map { |job| Agent::TaskStatus.display_task(Agent::TaskStatus.serialize(job)) }.join("\n").presence
    end

    def finish(answer)
      @fact_search_rounds = @metrics[:dispatched]['knowledge_search']
      current = @execution.current?
      answer = Memory::STALE unless current
      # Job turns have a single source of user-visible status, even on corrections
      # and provider failures. The live Telegram card owns its attached jobs.
      status = @shared_job_status || (@options[:telegram_job_status] && TelegramJobStatus.for_request(@chat_id, @message_id))
      shared = status&.jobs&.pluck(:id) || []
      if @execution.receipts.any? || shared.any?
        @metrics[:status] = 'receipt'
        parts = @execution.receipts.except(*shared).values
      elsif (linked = linked_job_status)
        @metrics[:status] = 'receipt'
        parts = [linked]
      elsif @execution.submission_attempted
        @metrics[:status] = 'rejected'
        parts = ['Запрос отклонён до запуска. Новых задач не создано.']
      elsif @execution.job_attempted
        @metrics[:status] = 'unconfirmed'
        parts = ['Не удалось подтвердить состояние задачи.']
      else
        @metrics[:status] ||= answer.present? ? 'ok' : 'no_answer'
        parts = [answer.presence]
        parts << FAILURE if answer.blank? && @user_initiated && !@execution.timer_notice
      end
      if @execution.mixed_text && current && @execution.job_attempted
        @metrics[:status] = 'mixed'
        parts.unshift(@execution.mixed_text)
      end
      sanitize_telegram_identity_links([*parts, @execution.timer_notice].compact.join("\n\n"))
    end
  end
end
