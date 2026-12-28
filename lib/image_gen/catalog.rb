module ImageGen
  # Single source of truth for the agent-selectable image-model catalog.
  #
  # The catalog lives in config (`image_gen.models` in settings.common.yml) so
  # adding/changing a model is a config-only change, consistent with how every
  # other model id in this repo is configured. Each entry:
  #   <key>:                      # stable enum value the agent picks in generate_image(model:)
  #     provider: atlas|flux|closerouter   # which ImageGen::ADAPTERS adapter serves it
  #     t2i:  'provider/model-id'          # text-to-image model id passed to adapter.submit(model:)
  #     edit: 'provider/model-id' | false  # image-edit model id, or false if edit unsupported
  #     desc: '...'                        # shown to the agent in the tool param description
  #
  # Read lazily + memoized: Settings is NOT loaded at tool-require time (boot.rb
  # requires the tools before app_configurator runs Settings.load!), so the
  # catalog can't be read inside a tool's static `parameters:` hash. The
  # generate_image tool defers the read via enum_source/desc_suffix_source
  # lambdas resolved in ToolRegistry.definitions_for (per-turn, at runtime).
  # Shared by the agent boundary and image tool when a photo is present.
  module EditIntent
    module_function

    VERB = /(?:измени(?:те)?|изменьте|меняй(?:те)?|передела(?:й|йте)|отредактиру(?:й|йте)|дорису(?:й|йте)|исправь(?:те)?|поправь(?:те)?(?=\s+(?:лицо|фото|картинку|изображение|портрет)\b)|обработа(?:й|йте)|перерису(?:й|йте)|замени(?:те)?|заменьте|убери(?:те)?|добавь(?:те)?|сними(?:те)?|раздень(?:те)?|переодень(?:те)?|поменя(?:й|йте)|объедини(?:те)?|соедини(?:те)?|совмести(?:те)?|смеша(?:й|йте)|edit|modify|change|replace|remove|add|combine|merge)/i
    TEXT_LOCATION = /(?:на\s+(?:афише|фото|картинке|изображении)|(?:on|in)\s+(?:the\s+)?(?:poster|photo|image))/i
    AGE_CHANGE = /\A\s*(?:повысь(?:те)?|понизь(?:те)?|измени(?:те)?|raise|lower|change)\s+(?:the\s+)?(?:возраст|age)(?:\s+(?:до|to)\s+(?<age>\d{1,3})(?:\s+(?:лет|год(?:а)?|years?(?:\s+old)?))?)?[.!]?\s*\z/i
    TEXT_CHANGE = /
      \A\s*(?:(?:пожалуйста|please)[,\s]+)?
      (?:замени(?:те)?|поменя(?:й|йте)|измени(?:те)?|replace|change)\s+
      (?:(?:только|only)\s+)?(?:#{TEXT_LOCATION}\s+)?
      (?:the\s+)?(?:текст|надпись|заголовок|title|caption|text)
      (?:\s+QUOTED)?(?:\s+(?:афиши|#{TEXT_LOCATION}))?
      \s+(?:на|to|with)\s+(?<replacement>\S.*)\z
    /ix
    ADDITIONAL_EDIT = /
      (?:\s+(?:и|а\s+также|and)\s+|[;,.!?]\s*)
      (?:(?:ещ[её]|также|also|then)\s+)?
      (?:
        (?:#{VERB}|сделай(?:те)?|перекрась(?:те)?|make|set)(?![[:alpha:]])
        |
        (?:фон|цвет|шрифт|рамку|логотип)\s+(?:на|в)\s+
        |
        (?:the\s+)?(?:background|colou?r|font|border|logo)\s+(?:to|with)\s+
      )
    /ix

    def edit_requested?(args, request:, photo_present:)
      args['edit_source'] == true || source_required?(request) || text_change?(request) ||
        (photo_present && (requested?(request) || use_reference?(request)))
    end

    def requested?(text)
      return true if age_change?(text)

      prose = text.to_s.gsub(/```.*?```|`[^`]*`|«[^»]*»|"[^"]*"/m, ' ')
      prose = prose.gsub(/(?<![[:alpha:]])(?:не|без|don't|do not)\s+(?:#{VERB})(?![[:alpha:]])/i, ' ')
      prose.match?(/(?<![[:alpha:]])(?:#{VERB})(?![[:alpha:]])/i)
    end

    def age_change?(text)
      AGE_CHANGE.match?(text.to_s)
    end

    def explicit_adult_age?(text)
      age = AGE_CHANGE.match(text.to_s)&.[](:age)
      age && age.to_i >= 18
    end

    def text_change?(text)
      TEXT_CHANGE.match?(unquoted_prose(text))
    end

    def exact_text_change?(text)
      replacement = TEXT_CHANGE.match(unquoted_prose(text))&.[](:replacement)
      !replacement.nil? && !ADDITIONAL_EDIT.match?(replacement)
    end

    def literal_replacement?(text)
      replacement = TEXT_CHANGE.match(unquoted_prose(text))&.[](:replacement).to_s
      replacement.start_with?('QUOTED') ||
        (!replacement.empty? && replacement[0].match?(/[[:upper:]\d]/))
    end

    def source_required?(text)
      prose = unquoted_prose(text)
      return false if prose.match?(/\A(?:нарисуй(?:те)?|рисуй(?:те)?|создай(?:те)?|сгенерируй(?:те)?|draw|create|generate)\s/i)

      requested?(text) &&
        prose.match?(/(?:фото|фотографи|исходник|афиш[а-яё]*|картинк|изображени|poster|photo|image|дорисуй|перерисуй|отредактируй)/i)
    end

    def unquoted_prose(text)
      text.to_s.gsub(/«[^»]*»|“[^”]*”|"[^"]*"|`[^`]*`/, ' QUOTED ').strip
    end

    def use_reference?(text)
      prose = unquoted_prose(text)
      prose = prose.gsub(/(?:не|без|don't|do not)\s+(?:использу(?:й|йте)|use|based\s+on)[^,.;!?]*/i, '')
      prose.match?(/(?:как|в\s+качестве)\s+референс|(?:по|на\s+основе)\s+(?:эт(?:ому|ой|ого)|найденн|референс)|по\s+референс|as\s+(?:an?\s+)?(?:image\s+)?reference|based\s+on\s+(?:this|the\s+(?:image|photo|reference))|use\s+(?:these|those|them|it)\s+to/i)
    end

    def find_photo_then_edit?(text)
      prose = text.to_s.gsub(/```.*?```|`[^`]*`|«[^»]*»|"[^"]*"/m, ' ')
      prose = prose.gsub(/(?<![[:alpha:]])(?:не|без|don't|do not)\s+(?:найди|поищи|погугли|ищи|find|search|google)(?![[:alpha:]])/i, ' ')
      prose = prose.gsub(/(?<![[:alpha:]])(?:не|без|don['’]t|do not|never)\s+(?:нарису(?:й|йте)|сгенериру(?:й|йте)|созда(?:й|йте)|сдела(?:й|йте)|draw|generate|create|make)(?![[:alpha:]])/i, ' ')
      search = /(?<![[:alpha:]])(?:найди|поищи|погугли|ищи|find|search|google)(?![[:alpha:]])/i
      return false unless prose.match?(/#{search}.{0,100}(?:фото|фотограф|картинк|изображени|референс|photo|image|picture|reference)/im)

      drawing = prose.match?(/(?<![[:alpha:]])(?:нарису(?:й|йте)|draw)(?![[:alpha:]])/i) ||
        prose.match?(/(?:сгенериру(?:й|йте)|созда(?:й|йте)|сдела(?:й|йте)|generate|create|make).{0,70}(?:картинк|изображени|иллюстрац|обложк|афиш|портрет|логотип|визуал|image|picture|illustration|poster|portrait|logo)/i)
      explicit_reference = prose.match?(/(?<![[:alpha:]])(?:референс[[:alpha:]]*|references?)(?![[:alpha:]])/i)
      return true if drawing && (explicit_reference || use_reference?(prose))
      return false unless requested?(prose)

      !drawing || prose.match?(/(?:на\s+(?:н[её]м|фото|картинк)|(?:дорису|отредактиру|измени)(?:й|йте)\s+(?:его|е[её]|фото))/i)
    end
  end

  module EditSource
    RECENT_WINDOW = 30 * 60
    module_function

    def implicit_message_id(ctx, request)
      return unless ctx[:user_initiated]
      reply_id = ctx[:reply_to_message_id].to_i
      return unless reply_id.positive? || EditIntent.literal_replacement?(request)

      scope = Message.where(chat_id: ctx[:chat_id], message_thread_id: ctx[:forum_thread_id])
        .where.not(attachment_photo_file_id: [nil, ''])
      return scope.where(message_id: reply_id).pick(:message_id) if reply_id.positive?

      current_id = ctx[:message_id].to_i
      scope = scope.where('message_id < ?', current_id) if current_id.positive?
      photos = scope.where('created_at >= ?', Time.now - RECENT_WINDOW)
        .where('message_id > 0').order(created_at: :desc).limit(2).pluck(:message_id, :role, :bg_task_external_id)
      return unless photos.one?

      message_id, role, correlation = photos.first
      return unless role == 'bot' && correlation.present?
      requester_id = ctx[:user]&.uid.to_i
      return unless requester_id.positive?

      intervening = Message.where(chat_id: ctx[:chat_id], message_thread_id: ctx[:forum_thread_id],
                                  user_uid: requester_id, role: 'user').where('message_id > ?', message_id)
      intervening = intervening.where('message_id < ?', current_id) if current_id.positive?
      return if intervening.exists?

      params = delivered_job(ctx[:chat_id], correlation)&.params_hash || {}
      message_id if (params['origin_user_id'] || params['user_uid']).to_i == requester_id
    end

    def prior_request(ctx)
      reply_id = ctx[:reply_to_message_id]
      return unless ctx[:user_initiated] && reply_id.is_a?(Integer) && reply_id.positive?
      return if ctx[:photo_source_message_id].to_i.positive? && ctx[:photo_source_message_id] != reply_id

      messages = Message.where(chat_id: ctx[:chat_id])
      scoped = ctx[:forum_chat] || !ctx[:forum_thread_id].nil?
      messages = messages.where(message_thread_id: ctx[:forum_thread_id]) if scoped
      photo = messages.find_by(message_id: reply_id, role: 'bot')
      return unless photo&.attachment_photo_file_id.present? && photo.bg_task_external_id.present?

      task = delivered_job(ctx[:chat_id], photo.bg_task_external_id)
      return unless task&.delivery_status == 'delivered'

      params = JSON.parse(task.params.to_s)
      receipt = params['delivery_receipt'] if params.is_a?(Hash)
      return unless receipt.is_a?(Hash) && receipt['message_id'] == reply_id
      return if scoped && params['forum_thread_id'] != ctx[:forum_thread_id]

      origin = params['origin_message_id']
      uid = params['origin_user_id'] || params['user_uid']
      return unless origin.is_a?(Integer) && origin.positive? && origin < reply_id && uid

      author = messages.find_by(message_id: origin, role: 'user', user_uid: uid)
      return unless author && !author.forwarded && params['request'].is_a?(String) && params['request'].present?

      composer = params['composer']
      inherited = params['prior_image_brief'] if composer.is_a?(Hash) && composer['prior_brief_adopted'] == true
      [inherited, params['request']].grep(String).filter_map(&:presence).uniq.join("\n").last(4_096)
    rescue JSON::ParserError
      nil
    end

    def delivered_job(chat_id, correlation)
      jobs = BackgroundTask.where(chat_id: chat_id, task_type: 'image_generate', status: 'done')
      if (id = correlation[/\Aimage-task:(\d+)\z/, 1])
        jobs.find_by(id: id, external_id: [nil, ''])
      else
        jobs.find_by(external_id: correlation)
      end
    end
  end

  module Catalog
    MAX_SOURCE_CANDIDATES = 24
    module_function

    def all
      @all ||= (Settings.image_gen&.dig('models') || {}).freeze
    end

    def keys
      all.keys
    end

    # Configured default catalog key, used when the agent omits or sends an
    # unknown model. Falls back to the first catalogued key if unset.
    def default_key
      Settings.image_gen&.dig('default_model') || keys.first
    end

    # Catalog entry hash for a key, or nil for blank/unknown keys.
    def entry(key)
      k = key.to_s
      k.empty? ? nil : all[k]
    end

    # Map any input to a valid catalog key: the given key if known, else default.
    def resolve_key(key)
      entry(key) ? key.to_s : default_key
    end

    def provider_for(key)
      (entry(resolve_key(key)) || {})['provider']
    end

    # Provider-specific model id for the mode (:text_to_image | :edit).
    # Returns nil when edit is unsupported (entry['edit'] == false) so the
    # caller passes model: nil and the adapter uses its configured default.
    def model_id_for(key, mode)
      e = entry(resolve_key(key)) || {}
      mode == :edit ? (e['edit'] || nil) : e['t2i']
    end

    def edit_supported?(key)
      e = entry(resolve_key(key)) || {}
      e['edit'] != false && !e['edit'].nil?
    end

    # True when the model can edit/combine MORE than one input image at once
    # (nano-banana family, flagged `multi_image: true` in config). Models
    # without the flag (Wan/Flux) take a single source image. The generate_image
    # worker uses this along with image_capacity after deduplicating sources.
    def multi_image?(key)
      !!((entry(resolve_key(key)) || {})['multi_image'])
    end

    # The model key a combine (>1 image) request auto-switches to: the configured
    # default if it's multi_image-capable, else the first catalogued multi_image
    # model. Falls back to default_key when no multi-image model exists; callers
    # must validate capability before submitting.
    def multi_image_default_key
      d = default_key
      return d if multi_image?(d)
      keys.find { |key| available_without_request?(key) && multi_image?(key) } || d
    end

    # Maximum sources the actual backend accepts, within the shared limit.
    def image_capacity(key)
      return 1 unless multi_image?(key)
      key.to_s.start_with?('qwen-') ? 3 : ImageGen::MAX_EDIT_IMAGES
    end

    def capable_model_for(count, excluded: [])
      ([default_key] + keys).uniq.find do |key|
        available_without_request?(key) && !excluded.include?(key) && edit_supported?(key) &&
          image_capacity(key) >= count && ImageGen::ADAPTERS.key?(provider_for(key))
      end
    end

    # Model names can be selections or exclusions. Match complete names and
    # unambiguous aliases with token boundaries, then classify the surrounding
    # clause so an excluded name cannot win merely because it is longer.
    def model_mentions(text)
      normalized = text.to_s.downcase.gsub(/нано[\s-]*банан(?:а|у|ы|ой|е)?/i, 'nano banana').gsub(/[-_]+/, ' ').gsub(/\s+/, ' ')
      aliases = keys.flat_map do |key|
        [key, *all[key]['aliases']].map do |label|
          name = label.downcase.tr('-_', ' ').gsub(/\s+/, ' ')
          [name, key, name.length]
        end
      end
      family_keys = keys.reject { |key| all[key]['opt_in'] }
      aliases += family_keys.filter_map do |key|
        family = key.downcase.split('-').first
        next if family.length < 3 || family_keys.count { |k| k.downcase.split('-').first == family } != 1
        [family, key, family.length]
      end
      sunburst = keys.find { |key| key.include?('sunburst') }
      aliases << ['sunburst', sunburst, 8] if sunburst
      bananas = keys.select { |key| key.start_with?('nano-banana-') }
      aliases << ['nano banana', bananas.first, 11] if bananas.one?
      occurrences = aliases.flat_map do |name, key, specificity|
        pattern = /(?<![[:alnum:]])#{Regexp.escape(name)}(?![[:alnum:]])/
        normalized.to_enum(:scan, pattern).map do
          match = Regexp.last_match
          { key: key, start: match.begin(0), finish: match.end(0), specificity: specificity }
        end
      end
      # Exact long names take precedence over family and alias matches inside them.
      selected = []
      occurrences.sort_by { |m| [-m[:specificity], m[:start]] }.each do |match|
        next if selected.any? { |other| match[:start] < other[:finish] && other[:start] < match[:finish] }
        selected << match
      end
      previous = nil
      selected.sort_by { |match| match[:start] }.map do |match|
        prefix = normalized[0...match[:start]]
        separator = previous && normalized[previous[:finish]...match[:start]]
        # A bare comma/conjunction continues a coordinated exclusion list.
        # A new instruction, contrast, or sentence ends that scope.
        list_continuation = previous && previous[:excluded] &&
          separator.match?(/\A\s*(?:,\s*[a-z0-9.+]+\s*)*(?:,|\/|&|и|and)\s*\z/i) &&
          !separator.match?(/(?<![[:alpha:]])(?:use|choose|select|generate|draw|but|instead)(?![[:alpha:]])/i)
        # An exclusion governs the model only when the text immediately
        # before the name is an exclusion phrase, not arbitrary scene nouns.
        governed = prefix.match?(/(?<![[:alpha:]])(?:не|без|кроме|исключая|избегай|not|without|avoid|exclude|don't|do not)\s+(?:(?:используй(?:те)?|использовать|используя|выбирай(?:те)?|выбирать|бери(?:те)?|применяй(?:те)?|применять|через|use|choose|select|using|the|модель|модели)\s+)*\z/i)
        excluded = list_continuation || governed
        previous = match.merge(excluded: !!excluded)
      end

    end

    def excluded_keys(text)
      model_mentions(text).select { |match| match[:excluded] }.map { |match| match[:key] }.uniq
    end

    def requested_key(text)
      mentions = model_mentions(text)
      excluded = mentions.select { |match| match[:excluded] }.map { |match| match[:key] }
      positive = mentions.reject { |match| match[:excluded] || excluded.include?(match[:key]) }
      positive.max_by { |match| match[:specificity] }&.fetch(:key)
    end

    def ambiguous_banana_request?(text)
      return false unless keys.count { |key| key.start_with?('nano-banana-') } > 1
      return false if requested_key(text)
      text.to_s.match?(/(?<![[:alpha:]])(?:через|используй(?:те)?|using|use)\s+(?:нано[\s-]*банан(?:а|у|ы|ой|е)?|nano[\s-]*banana)(?![[:alnum:]])/i) &&
        !text.to_s.match?(/(?:не|без|not|without)\s+(?:через\s+|используй(?:те)?\s+)?(?:нано[\s-]*банан|nano[\s-]*banana)/i)
    end

    def allowed_key(suggested, excluded = [])
      ([suggested, default_key] + keys).compact.uniq.find { |key| available_without_request?(key) && !excluded.include?(key) }
    end

    def available_without_request?(key)
      model = entry(key)
      model && (key == default_key || !model['opt_in'])
    end

    # --- tool-schema derivation (called from ToolRegistry.definitions_for) ---

    def enum
      keys
    end

    def describe_options
      all.map { |k, e| "#{k} — #{e['desc']}" }.join("\n")
    end

    # Test seam: drop the memoized catalog (tests mutate Settings.image_gen).
    def reset!
      @all = nil
    end
  end
end
