module Agent
  class Turn
    private

    def register_trusted_action(payload)
      normalized = JSON.parse(JSON.generate(payload))
      canonical = canonical_json(normalized)
      @evidence_sequence += 1
      records = evidence_records(normalized, canonical: canonical, sequence: @evidence_sequence)
      identities = records.map { |record| record[:identity] }
      @trusted_action_payloads[canonical] = identities
      records.each { |record| @latest_evidence[record[:identity]] = record }
      @latest_evidence_batch = records
    end

    def record_task_status_evidence(text)
      payload = JSON.parse(text)
      return unless payload.is_a?(Hash) && payload['status'] == 'ok' && payload['tasks'].is_a?(Array)

      states = payload['tasks'].flat_map do |task|
        next [] unless task.is_a?(Hash)
        states_from_task(task['status'], task['phase'])
      end
      @latest_evidence_batch = [] if states.empty?
    rescue JSON::ParserError
      nil
    end

    def evidence_records(payload, canonical:, sequence:)
      items = Array(payload['items'])
      sources = if items.empty?
        [{
          'action' => payload['action'], 'task_id' => payload['task_id'],
          'task_type' => payload['task_type'], 'status' => payload['status'],
          'phase' => payload['phase'], 'delivery' => payload['delivery'],
        }]
      else
        items
      end

      sources.filter_map do |item|
        action = item['action'].to_s
        task_id = item['task_id']
        task_type = item['task_type']&.to_s
        next unless task_id.is_a?(Integer) && task_id.positive?

        identity = [action, task_id, task_type]
        {
          identity: identity, action: action, task_id: task_id, task_type: task_type,
          states: states_from_evidence(item), canonical: canonical, sequence: sequence,
        }
      end.tap do |records|
        # Non-task deferred/error outcomes can still be trusted for exact
        # unwrapping, but never authorize a task-state claim.
        if records.empty?
          records << {
            identity: [payload['action'].to_s, nil, payload['task_type']&.to_s],
            action: payload['action'].to_s, task_id: nil, task_type: payload['task_type']&.to_s,
            states: states_from_evidence(payload), canonical: canonical, sequence: sequence,
          }
        end
      end
    end

    # Specific phase/delivery always outranks coarse action status. In
    # particular processing is not queued, and completed+unknown is not sent.
    def states_from_evidence(payload)
      phase = payload['phase'].to_s
      delivery = payload['delivery'].to_s
      states = case phase
      when 'queued' then [:queued]
      when 'processing', 'delivering', 'persisting_delivery' then [:running]
      when 'retrying' then %i[running retrying]
      when 'completed' then [:completed]
      when 'failed' then [:failed]
      when 'cancelled' then [:cancelled]
      when 'deferred' then [:deferred]
      else
        case payload['status'].to_s
        when 'pending', 'queued' then [:queued]
        when 'done', 'sent' then [:completed]
        when 'failed' then [:failed]
        when 'cancelled' then [:cancelled]
        when 'deferred' then [:deferred]
        else []
        end
      end
      states << :sent if delivery == 'delivered'
      states << :failed if delivery == 'failed'
      states.uniq
    end

    def states_from_task(status, phase)
      values = [status, phase].compact.map(&:to_s)
      states = []
      states << :queued if values.include?('queued')
      states << :running if (values & %w[processing delivering persisting_delivery]).any?
      states << :retrying if values.include?('retrying')
      states << :completed if (values & %w[done completed]).any?
      states << :failed if values.include?('failed')
      states << :cancelled if values.include?('cancelled')
      states
    end

    def operational_claim_unverified?(text)
      claims = operational_claims(text)
      return false if claims.empty?

      allowed = {
        queued: [:queued], running: %i[running retrying], retrying: [:retrying],
        completed: %i[completed sent], delivered: [:sent], failed: [:failed], cancelled: [:cancelled]
      }
      claims.any? do |claim|
        evidence = evidence_for_claim(claim)
        evidence.nil? || (allowed.fetch(claim[:kind]) & evidence[:states]).empty?
      end
    end

    def operational_claims(text)
      value = text.to_s
      segments = value.split(/(?<=[.!?])\s+|[;\n]+/).reject(&:empty?)
      claims = segments.flat_map do |segment|
        operational_claim_kinds(segment).map do |kind|
          {
            kind: kind,
            task_id: explicit_task_id(segment),
            task_type: claim_task_type(segment) || claim_task_type(@text.to_s),
          }
        end
      end

      if operational_followup_request?
        claims << { kind: :completed, task_id: explicit_task_id(value),
                    task_type: claim_task_type(value) || claim_task_type(@text.to_s) } if value.match?(/\A\s*(?:готов[оа]?|сделано)[!?.\s]*\z/i)
        claims << { kind: :delivered, task_id: explicit_task_id(value),
                    task_type: claim_task_type(value) || claim_task_type(@text.to_s) } if value.match?(/(?:смотри\s+выше|я\s+уже\s+отправил|она\s+пришла|вс[её]\s+есть|уже\s+в\s+чате|в\s+чате)[!?.\s]*\z/i)
      end

      (claims + structured_operational_claims(value)).uniq
    end

    def operational_claim_kinds(value)
      kinds = []
      subject = '(?:картинк|изображени|видео|задач|трек|генераци)\\w*'
      en_subject = '(?:image|video|task|track|generation)'
      kinds << :queued if value.match?(/#{en_subject}.{0,40}\b(?:queued|enqueued)\b|#{subject}.{0,50}(?:в\s+очеред|поставлен\w*\s+в\s+очеред)|поставил\w*\s+в\s+очеред/i)
      kinds << :retrying if value.match?(/#{en_subject}.{0,40}\bretrying\b|#{subject}.{0,50}(?:повторн\w*\s+попыт|перезапущ)/i)
      kinds << :running if value.match?(/#{en_subject}.{0,40}\b(?:running|processing|still\s+in\s+(?:the\s+)?oven)\b|#{subject}.{0,60}(?:в\s+работ|обрабаты|генериру(?:ется|ю|ем)|рису(?:ется|ю|ем)|в\s+печ)|(?:ещ[её]|вс[её])\s+(?:в\s+)?печ/i)
      completion_link = '(?:\\s+|\\s*[,—:-]\\s*)' \
                        '(?:(?:задача\\s*)?#?\\d+\\s*[,—:-]?\\s*)?' \
                        '(?:(?:уже|успешно|полностью|наконец|теперь)\\s+){0,2}'
      completed_ru = '(?:' \
                     "картинка\\b#{completion_link}(?<!будет\\s)(?:готова|сгенерирована|завершена)|" \
                     "изображение\\b#{completion_link}(?<!будет\\s)(?:готово|сгенерировано|завершено)|" \
                     "видео\\b#{completion_link}(?<!будет\\s)(?:готово|сгенерировано|завершено)|" \
                     "задача\\b#{completion_link}(?<!будет\\s)(?:готова|завершена)|" \
                     "трек\\b#{completion_link}(?<!будет\\s)(?:готов|сгенерирован|заверш[её]н)|" \
                     "генерация\\b#{completion_link}(?<!будет\\s)(?:готова|завершена)" \
                     ')\\b'
      kinds << :completed if value.match?(/#{en_subject}.{0,40}\b(?:completed|generated|done)\b|#{completed_ru}/i)
      kinds << :delivered if value.match?(/#{en_subject}.{0,40}\b(?:delivered|sent)\b|#{subject}.{0,60}(?<!будет\s)(?:отправлен|доставлен|уже.{0,20}(?:выше|в\s+чат))/i)
      kinds << :failed if value.match?(/#{en_subject}.{0,40}\bfailed\b|#{subject}.{0,50}(?:упал|не\s+удал|ошибк)/i)
      kinds << :cancelled if value.match?(/#{en_subject}.{0,40}\b(?:cancelled|canceled)\b|#{subject}.{0,50}отмен(?:ена|ено|ён|ен|или)/i)
      kinds.uniq
    end

    # JSON examples are allowed as syntax examples, but a literal that carries
    # a task identity plus lifecycle fields is still an operational claim. Parse
    # those fields instead of exempting the whole code/JSON block by context.
    def structured_operational_claims(text)
      json_candidates(text).flat_map do |candidate|
        structured_claim_nodes(JSON.parse(candidate))
      rescue JSON::ParserError
        []
      end.uniq
    end

    def structured_claim_nodes(node)
      case node
      when Array
        node.flat_map { |item| structured_claim_nodes(item) }
      when Hash
        hash = node.transform_keys(&:to_s)
        nested = hash.values.select { |value| value.is_a?(Hash) || value.is_a?(Array) }
                     .flat_map { |value| structured_claim_nodes(value) }
        task_id = hash['task_id'] || hash['id']
        action = hash['action'].to_s
        task_type = hash['task_type'].to_s.empty? ? hash['type'].to_s : hash['task_type'].to_s
        identified = task_id.is_a?(Integer) && task_id.positive?
        identified ||= action.match?(/\A(?:generate_image|generate_video|compose_song|add_vocals|cover_audio|cover_art|convert_to_wav|separate_vocals)\z/)
        identified ||= task_type.match?(/\A(?:image_generate|video_generate|suno_[a-z0-9_]+)\z/)
        return nested unless identified

        phase = hash['phase'].to_s
        status = hash['status'].to_s
        delivery = hash['delivery'].to_s
        kinds = case phase
        when 'queued' then [:queued]
        when 'processing', 'delivering', 'persisting_delivery' then [:running]
        when 'retrying' then [:retrying]
        when 'completed' then [:completed]
        when 'failed' then [:failed]
        when 'cancelled' then [:cancelled]
        else
          case status
          when 'queued', 'pending' then [:queued]
          when 'sent', 'done', 'completed' then [:completed]
          when 'failed' then [:failed]
          when 'cancelled' then [:cancelled]
          else []
          end
        end
        kinds << :delivered if delivery == 'delivered'
        kinds << :failed if delivery == 'failed'
        inferred_type = if task_type == 'image_generate' || task_type == 'suno_cover_art' || action == 'generate_image' || action == 'cover_art'
          :image
        elsif task_type.start_with?('suno_') || %w[compose_song add_vocals cover_audio convert_to_wav separate_vocals].include?(action)
          :audio
        else
          claim_task_type(task_type) || claim_task_type(action)
        end
        own = kinds.uniq.map do |kind|
          { kind: kind, task_id: task_id.is_a?(Integer) && task_id.positive? ? task_id : nil,
            task_type: inferred_type }
        end
        own + nested
      else
        []
      end
    end

    def evidence_for_claim(claim)
      candidates = if claim[:task_id]
        @latest_evidence.values.select { |record| record[:task_id] == claim[:task_id] }
      else
        @latest_evidence_batch.select { |record| record[:task_id] }
      end
      candidates = candidates.select { |record| task_type_matches?(record[:task_type], claim[:task_type]) } if claim[:task_type]
      if @video_results.any? && !task_status_request_args
        ids = @video_results.values.filter_map(&:task_id)
        candidates = candidates.reject { |record| record[:task_type] == 'video_generate' && !ids.include?(record[:task_id]) }
      end
      candidates.uniq { |record| record[:identity] }.one? ? candidates.first : nil
    end

    def explicit_task_id(text)
      match = text.to_s.match(/(?:задач[аи]?|task)\s*#?\s*(\d+)|#(\d+)/i)
      (match&.captures&.compact&.first || 0).to_i.then { |id| id.positive? ? id : nil }
    end

    def claim_task_type(text)
      value = text.to_s
      return :image if value.match?(/картинк|изображени|image|рисунк/i)
      return :video if value.match?(/видео|video/i)
      return :audio if value.match?(/трек|песн|аудио|song|track|music/i)
      nil
    end

    def task_type_matches?(actual, requested)
      return true unless requested
      value = actual.to_s
      case requested
      when :image then value.include?('image') || value.include?('cover_art')
      when :video then value == 'video_generate'
      when :audio
        return false if value == 'suno_cover_art' || value.include?('cover_art')
        value.include?('suno') || value.include?('audio') || value.include?('vocal') || value.include?('separation')
      else value == requested.to_s
      end
    end

    def operational_followup_request?
      @text.to_s.match?(/(?:где|готов|пришл|пришла|отправ|достав|статус|задач|картинк|изображени|видео|трек|ещ[её]|what.*status|where.*(?:image|video|task|track))/i)
    end

    def append_trusted_task_ids(text)
      return text if @last_action_tool == 'generate_image' && compound_image_reply?

      claims = operational_claims(text)
      matched = claims.filter_map { |claim| evidence_for_claim(claim) }
      records = claims.empty? || matched.empty? ? @latest_evidence_batch : matched
      if @video_results.any? && !task_status_request_args
        ids = @video_results.values.filter_map(&:task_id)
        records = records.reject { |record| record[:task_type] == 'video_generate' && !ids.include?(record[:task_id]) }
      end
      ids = records.filter_map { |record| record[:task_id] }.uniq
      ids -= @shared_job_status.jobs.pluck(:id) if @shared_job_status
      return text if ids.empty?
      missing = ids.reject { |id| text.match?(/(?:задач[аи]?\s*#?\s*|#)#{Regexp.escape(id.to_s)}\b/i) }
      return text if missing.empty?

      label = missing.length == 1 ? "задача ##{missing.first}" : "задачи: #{missing.map { |id| "##{id}" }.join(', ')}"
      "#{text.rstrip} (#{label})"
    end
  end
end
