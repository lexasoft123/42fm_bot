require_relative 'operations'
require_relative 'threads'
require_relative 'mixed_reply'

module AgentV2
  # The catalog is only a projection. Authorization runs again on the final
  # operation, including calls fabricated by a provider or replayed after edits.
  class Execution
    include Operations

    PUBLIC_READS = %w[calculate radio_current_track radio_listeners radio_queue].freeze
    NETWORK = %w[google_search fetch_page weather horoscope].freeze
    OPEN_RESULTS = (PUBLIC_READS + NETWORK + ['load_skill']).freeze
    LIMITED = %w[knowledge_add knowledge_delete remember forget set_rule repeal_rule challenge_rule court_rule].freeze
    MAX_RESULT = 12_000
    IMAGE_SERIES = 'Для серии из 2–8 картинок передай все generate_image вместе, в каждом свой полный prompt и routing.series с одной и той же дословной цитатой просьбы о серии из request. Не дроби серию по ходам.'.freeze
    attr_reader :images, :receipts, :timer_notice, :mixed_text, :job_attempted, :submission_attempted
    attr_writer :private_input

    def initialize(options, context, metrics, checkpoint, first_answer)
      @first_answer = first_answer
      @options, @ctx, @metrics, @checkpoint = options, context, metrics, checkpoint
      @user, @chat, @text = context.values_at(:user, :chat_id, :request_text)
      @excluded = Array(options[:excluded_tools]).map(&:to_s)
      @interactive = context[:user_initiated] && !options[:wakeup] && !options[:forwarded] &&
        options[:requester_uid].to_i.positive? && options[:requester_uid] == @user&.uid
      @refs, @images, @receipts, @executed, @references = {}, [], {}, {}, {}
      @memory = Memory.new(@chat, @refs)
      @sources = Agent::ReadDependencies.new
      @user_urls = URI::DEFAULT_PARSER.extract(@text, %w[http https])
      @urls = @user_urls.dup
      @outputs = {}
      @prerequisites = {}
      @control = @text.strip.match(CoverRevision::CONTROL)
      if @interactive && options[:message_id].to_i.positive? && !@excluded.include?('cover_audio')
        @ctx[:cover_revision] = CoverRevision.for_reply(options, feedback_id: @control && @control[1].to_i)
      end
    end

    def invalid_confirmation?
      @control && !@ctx[:cover_revision]&.confirmation_id
    end

    def current?
      @memory.current?
    end

    def revise!(correction)
      @mixed_text = nil
      @text_span = nil
      @correction = correction
      @job_observed = false
      @corrected = true
      @private_input = true
      @ctx.delete(:cover_revision)
      @images.clear
      @refs.clear
      @urls.clear
    end

    def discovery(conversation, api_type)
      names = eligible
      Discovery.new(conversation, names, []) do |name|
        case name
        when 'load_skill' then Skills.definition(conversation)
        when 'load_threads' then Threads.definition(conversation)
        when Wakeup::NAME then Wakeup.definition(conversation)
        else
          tool = Agent::ToolRegistry.find(name)
          definition = Agent::ToolRegistry.definition_for(tool, api_type: api_type)
          fields = (definition[:input_schema] || definition.dig(:function, :parameters))[:properties]
          if @interactive && !@control && job_tool?(tool)
            MixedReply.offer(fields)
            if name == 'generate_image'
              fields.fetch('routing').fetch(:properties)['series'] = { type: 'string', minLength: 4,
                description: 'Цитата просьбы о серии вместо deliverables. Для одной картинки пропусти.' }
            end
          end
          if defined?(SunoSource::DESCRIPTIONS) && SunoSource::DESCRIPTIONS.key?(name)
            (definition[:function] || definition)[:description] = SunoSource::DESCRIPTIONS.fetch(name)
          elsif name == 'generate_image' && defined?(ImageGen::HARNESS_DESCRIPTION)
            (definition[:function] || definition)[:description] = "#{ImageGen::HARNESS_DESCRIPTION} #{IMAGE_SERIES}"
            fields.fetch('prompt')[:description] = ImageGen::HARNESS_PROMPT_DESCRIPTION
          elsif name == 'compose_song' && defined?(SunoSongBrief::HARNESS_STYLE_DESCRIPTION)
            fields.fetch('music_requirements')[:description] = SunoSongBrief::HARNESS_STYLE_DESCRIPTION
            fields.fetch('model')[:description] = SUNO_MODEL_PARAM[:description]
          elsif name == 'google_search' && !writable?
            fields['media_type'][:enum] = ['text']
          elsif name == 'cover_audio' && @ctx[:cover_revision]
            fields['replace_fields'] = { type: 'array', items: { type: 'string', enum: CoverRevision::REPLACEABLE },
              description: 'Поля, которые пользователь прямо попросил изменить. Остальные наследуются.' }
          end
          definition
        end
      end
    end

    def record_attempts(calls, catalog)
      calls.each do |call|
        name = call[:name]
        next if name == Discovery::NAME

        label = catalog.offered?(name) ? name : 'unavailable'
        @metrics[:attempted][label] += 1
        tool = Agent::ToolRegistry.find(label)
        @job_attempted = true if tool && job_tool?(tool, call[:input])
        @submission_attempted = true if tool&.effect == :paid
      end
    end

    def batch(calls, catalog)
      errors = calls.map { |c| catalog.reject_reason(c[:name], c[:input]) }
      if errors.any?
        return calls.zip(errors).map do |call, error|
          details = {}
          if error == 'invalid_arguments'
            details[:invalid_fields] = catalog.invalid_fields(call[:name], call[:input])
            details[:hint] = IMAGE_SERIES if calls.size > 1 && call[:name] == 'generate_image'
          end
          deny(error || 'invalid_batch', **details)
        end
      end
      if calls.map { |c| read?(c[:name], c[:input]) }.uniq.size > 1
        return calls.map { deny('finish_reads_before_actions') }
      end
      calls = calls.map do |call|
        next call unless call[:name] == 'fetch_page'

        input = call[:input]
        source = WebSearch::PublicFetch.authorized_page(input['url'], @urls)
        call.merge(input: input.merge('url' => source))
      end
      return parallel(calls) if parallel?(calls)

      routes = calls.map { |call| prepare_route(call[:name], call[:input]) }
      error = routes.find { |route| route.is_a?(String) }
      return calls.map { deny(error) } if error

      slots = {}
      error = prepare_outputs(calls, routes, slots)
      return calls.map { deny(error) } if error

      calls.each_with_index.map { |c, i| execute(c[:name], c[:input], routes[i], slots[i]) }
    end

    private

    def job_tool?(tool, input = nil)
      tool.effect == :paid || tool.name == 'task_status' ||
        (tool.name == 'inspect_bot_state' && (!input || input['view'] == 'tasks' || input.key?('task_id')))
    end

    def writable?
      @interactive && !@corrected && @options[:message_id].to_i.positive?
    end

    def read?(name, input)
      return true if %w[load_skill load_threads].include?(name)
      return %w[text reference].include?(input['media_type']) if name == 'google_search'

      %i[read external_read].include?(Agent::ToolRegistry.find(name)&.effect)
    end

    def eligible
      return [] unless @options.fetch(:tools_enabled, true)
      names = Agent::ToolRegistry.available_for(user_role: @user&.role, exclude_names: @excluded).map(&:name)
      names -= %w[radio_current_track radio_queue radio_listeners radio_history radio_meta radio_request radio_remove] unless @ctx[:radio]
      return writable? && !invalid_confirmation? ? names & ['cover_audio'] : [] if @control
      return names & PUBLIC_READS unless @interactive || @options[:wakeup]

      names -= %w[cancel_task get_random_phrase]
      names.delete('inspect_bot_state') if @memory.restricted?(@ctx) || @options[:wakeup]
      names.delete('generate_video') unless defined?(VideoGen) && VideoGen.enabled?
      names.delete('view_image') unless @ctx[:can_view_image]
      names -= Memory::LOOKUPS + LIMITED if @memory.restricted?(@ctx)
      names -= HindsightMemory::TOOLS unless HindsightMemory.available_for_lookup?(@chat) && !HindsightMemory.fact_search?(@chat)
      names -= NETWORK if @corrected || @private_results
      unless writable?
        names.select! { |name| read?(name, 'media_type' => 'text') }
      end
      names << 'load_skill' if @interactive && !@excluded.include?('load_skill')
      if @interactive && @ctx[:message_id].to_i.positive? && names.include?('load_messages') && !@excluded.include?('load_threads')
        names << 'load_threads'
      end
      names << Wakeup::NAME if writable? && !@excluded.include?(Wakeup::NAME)
      names
    end

    def deny(reason, **details)
      @metrics[:denied][reason] += 1
      details[:hint] = IMAGE_SERIES if %w[invalid_series provide_routing_series_or_distinct_deliverables].include?(reason)
      JSON.generate(status: reason, **details)
    end

    def allowed?(name, input)
      return false unless current? && eligible.include?(name)
      return false unless read?(name, input) || writable?
      if name == 'fetch_page'
        return input['url'].present? && @urls.include?(input['url'])
      end
      if input['upload_url'].present?
        url = input['upload_url']
        return false unless @user_urls.include?(url) && WebSearch::PublicFetch.public_url?(url)
      end
      return true unless NETWORK.include?(name)
      query = input['query'] || input['city'] || input['username']
      return false unless query.is_a?(String) && query.strip.length.between?(1, 600)
      return true unless @private_input

      @text.include?(query) && (name != 'google_search' || input.dig('routing', 'public_query') == query)
    end

    def prepare_route(name, input)
      tool = Agent::ToolRegistry.find(name)
      return unless tool
      routing = input.fetch('routing', {})
      # Text and media are independent outputs. Keep valid writing across
      # routing corrections, but never accept it after observing the job.
      if routing['also_reply'] || routing['text_reply']
        draft = MixedReply.extract(routing['text_reply'], @text, @correction) if routing['also_reply']
        return 'provide_separate_text_with_two_user_quotes' unless draft
        @mixed_text, @text_span = draft unless @job_observed || @mixed_text
      end
      route = Agent::ToolRouting.parse(@ctx, @text, routing.except('also_reply', 'text_reply', 'series'), tool: tool)
      return 'invalid_routing' unless route
      return 'confirmation_scope' if @control && (route.deliverables || route.source || input['retry_of_task_id'] || input['upload_url'].present? || input['with_cover_art'] || input['max_mode'])

      route
    end

    # Freeze all paid partitions before the first effect. A series shares one
    # user quote, so its ordered positions replace distinct quoted spans.
    def prepare_outputs(calls, routes, slots)
      proposed = {}
      calls.each_index.group_by { |i| calls[i][:name] }.each do |name, indices|
        next unless Agent::ToolRegistry.find(name)&.effect == :paid

        parts = indices.map { |i| routes[i].deliverables }
        return 'output_conflict' unless parts.uniq.size == 1
        quotes = indices.map { |i| calls[i][:input].dig('routing', 'series') }
        if quotes.any?
          span = Agent::ToolRouting.instruction_span(@text, quotes.first)
          prompts = indices.map { |i| calls[i][:input]['prompt'].to_s.squish }
          return 'invalid_series' unless span && quotes.uniq.size == 1 && !parts.first && indices.size.between?(2, 8) &&
            prompts.none?(&:empty?) && prompts.uniq.size == prompts.size
          return 'exclude_text_reply_from_media_deliverables' if @text_span&.overlap?(span)
          # A partial replay must not move an already charged panel to a vacant slot.
          proposed[name] = ['series', span.begin, span.end, Digest::SHA256.hexdigest(prompts.to_json)]
          indices.each_with_index { |index, position| slots[index] = position }
        else
          if indices.size > 1 && !parts.first && indices.map { |i| calls[i][:input] }.uniq.size > 1
            return name == 'generate_image' ? 'provide_routing_series_or_distinct_deliverables' : 'provide_distinct_deliverables'
          end
          proposed[name] = Array(parts.first).map do |id, range|
            return 'exclude_text_reply_from_media_deliverables' if id.nil? && @text_span&.overlap?(range)
            [id, range.begin, range.end]
          end
        end
        return 'output_conflict' if @outputs.key?(name) && @outputs[name] != proposed[name]
      end
      @outputs.merge!(proposed)
      nil
    end

    def execute(name, input, route, position)
      @checkpoint.call
      scope = position ? [name, 'series', position] : [name, *route&.deliverable]
      slot = position || route&.deliverables&.index(route.deliverable)
      if slot && !@executed.key?(scope)
        @receipts[scope] ||= "Задание №#{slot + 1} отклонено до запуска."
      end
      unless allowed?(name, input)
        return deny('denied', sent: false, reason: 'outside_allowed_sources_or_turn', hint: 'Запрос не отправлен. Используй ссылку из запроса или поиска. Доступность сайта неизвестна.') if name == 'fetch_page'
        return deny('denied')
      end
      if name == 'load_skill'
        @metrics[:dispatched][name] += 1
        return Skills.load(input).to_json
      end
      if name == 'load_threads'
        @private_results = true
        @metrics[:dispatched][name] += 1
        return Threads.load(@ctx, input['scope']).to_json
      end
      return schedule(input) if name == Wakeup::NAME

      tool = Agent::ToolRegistry.find(name)
      args = input.except('routing')
      if tool.resolve_target
        resolved = tool.resolve_target.call(args, @ctx)
        return resolved.user_text if resolved.is_a?(Agent::ToolResult)
        return deny('target_conflict') unless args.all? { |field, value| value.blank? || resolved[field] == value }
        args = resolved
      end
      if name == 'cover_audio' && (revision = @ctx[:cover_revision]) && !revision.confirmation_id
        @job_observed = true
        @receipts[:confirmation] = "Для платной правки кавера ##{revision.job.id} отправь «бот /cover #{@ctx[:message_id]}»."
        return deny('confirmation_required')
      end
      key = [name, args] if !read?(name, input)
      key = scope if tool.effect == :paid
      return @executed[key] if key && @executed.key?(key)

      context = operation_context(tool, args, route, scope, slot)
      return deny('missing_dependency_or_source') unless context
      @checkpoint.call
      return deny('stale') unless current?
      return deny('unauthorized') if key && !authorized?
      @job_observed = true if job_tool?(tool, input)
      @first_answer&.action! if key
      @executed[key] = JSON.generate(status: 'outcome_unknown') if key
      @metrics[:dispatched][name] += 1
      @private_results = true unless OPEN_RESULTS.include?(name)
      # A handler may enqueue before it raises. Keep an uncertain receipt
      # until a typed job or an explicit pre-submission failure replaces it.
      if tool.effect == :paid
        @receipts[scope] = 'Не удалось подтвердить запуск задачи. Проверь очередь перед повтором.'
      end
      result = invoke(tool, args, context)
      output = render(name, args, result, context[:media_queue]&.task)
      if tool.effect == :paid
        if result.is_a?(Agent::ToolResult) && result.task_id
          @receipts.delete(scope)
        elsif result.is_a?(Agent::ToolResult) && (result.deferred? || result.action_status == 'failed')
          @receipts[scope] = result.user_text
        elsif result.is_a?(String)
          @receipts[scope] = result
        end
      end
      if key
        # A local rejection before queue admission is safe to correct. An
        # exception or an uncertain result retains the reservation.
        if context[:media_queue] && !context[:media_queue].task &&
           (result.is_a?(String) || (result.is_a?(Agent::ToolResult) && result.action_status == 'failed'))
          @executed.delete(key)
        else
          @executed[key] = output
        end
      end
      output
    rescue MediaQueue::Rejected
      @receipts[scope] = 'Не удалось поставить задачу в очередь.' if scope
      deny('queue_rejected')
    rescue StandardError => e
      LOGGER.warn "[chat=#{@chat}] tool #{name} failed: #{e.class}" if defined?(LOGGER)
      deny(key ? 'outcome_unknown' : 'tool_failed')
    end

    def authorized?
      return false unless writable?
      if @control
        revision = @ctx.fetch(:cover_revision)
        fresh = CoverRevision.for_reply(@options, feedback_id: revision.confirmation_id)
        return false unless fresh && fresh.job.id == revision.job.id && fresh.feedback == revision.feedback
      end
      origin = Wakeup.origin(@options)
      return false unless origin && !origin.edited_at
      principal = User.find_by(uid: @user.uid)
      principal && principal.role == @user.role &&
        (Chat.where(chat_id: @chat, authorized: true).exists? || (@ctx[:private_chat] && principal.super_admin?))
    end

    def schedule(input)
      return deny('unauthorized') unless authorized?
      @first_answer&.action!
      task = Wakeup.schedule(@options, input)
      return deny('schedule_failed') unless task&.run_at
      @metrics[:dispatched][Wakeup::NAME] += 1
      @timer_notice = "Таймер установлен. Вернусь к запросу через #{[(task.run_at - Time.now).ceil, 1].max} сек."
      JSON.generate(status: 'scheduled', task_id: task.id, due: task.run_at.iso8601)
    end

    def invoke(tool, args, context)
      if %w[task_status inspect_bot_state].include?(tool.name)
        context[:record_tasks] = ->(tasks) do
          tasks.each { |task| @receipts[task[:id]] = Agent::TaskStatus.display_task(task) }
        end
      end
      progress = @options[:progress]
      progress.tool_started(tool.name) if progress.respond_to?(:tool_started)
      result = tool.handler.call(args, context)
      result
    ensure
      if progress.respond_to?(:tool_finished)
        outcome = result.is_a?(Agent::ToolResult) ? result.action_status&.to_sym : nil
        outcome = :done if outcome == :sent
        outcome = :failed if tool.name == 'fetch_page' && Agent::ParallelReads.page_failed?(result)
        progress.tool_finished(tool.name, outcome: outcome || (result ? :finished : :failed))
      end
    end

    def render(name, args, result, task)
      if task&.run_at && task.status == 'pending'
        @receipts[task.id] = MediaQueue.receipt(task)
        return JSON.generate(status: 'deferred', task_id: task.id, due: task.run_at.iso8601)
      end
      if task && !task.previously_new_record?
        result = Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(task)])
      end
      if result.is_a?(Agent::ToolResult)
        if result.action?
          if result.task_id || (name == 'task_status' && !result.items)
            @receipts[result.task_id || :task_status] = result.display_text || result.user_text
          end
          return JSON.generate(result.action_payload)
        elsif result.image?
          @images << result.image.merge(message_id: args['message_id'])
        end
        return result.user_text
      end
      if %w[knowledge_search load_messages].include?(name) && result.is_a?(String) && !Agent::ParallelReads.failed?(name, result)
        @sources.record(:read, "#{name} #{args.to_json}", result)
      end
      name == 'fetch_page' ? result.to_s : result.to_s.first(MAX_RESULT)
    end
  end
end
