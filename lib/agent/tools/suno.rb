require 'json'
require 'digest'
require_relative 'task_status'
require_relative '_suno_title'
require_relative '_suno_harness_brief'
require_relative '../song_revision'
require_relative '_suno_language_rule'
require_relative '../../pending_audio_request'

module SunoSongBrief
  module_function

  METAL_GENRES = {
    /\A(?:х[еэ]ви[ -]*метал{1,2}|heavy[ -]+metal)\z/i => 'heavy metal',
    /\A(?:пау[еэ]р[ -]*метал{1,2}|power[ -]+metal)\z/i => 'power metal'
  }.freeze

  # Check the latest instruction first. A lyric, title or song topic can itself mention MIDI.
  MIDI_TERM = /(?:\b(?:midi|миди)\b|\.mid\b)/i
  MIDI_REQUEST = /(?:\b(?:с|под|по|поверх|через|добавь|сохрани|сохранить|preserve|keep|over|используй|примени|создай|сделай|нужен|with|using|use|add|via|generate)
                  \s+(?:(?:a|the|этот|мой|этим|моим|точн[а-я]+|исходн[а-я]+|original|exact|fixed)\s+)?|(?:^|[,;:])\s*)#{MIDI_TERM}/ix
  MIDI_EXCLUSION = /\b(?:без|не|нет|no|not|never|without|don['’]t)\b[^,.!?;\n]{0,40}#{MIDI_TERM}/i

  def vocal_midi_intent(args, revision, *requests)
    requests.compact.uniq.each do |text|
      [args['lyrics'], args['chorus'], revision&.dig(:lyrics)].compact.each do |literal|
        text = text.gsub(literal, '') if literal.is_a?(String) && !literal.empty?
      end
      text = text.gsub(/«[^»]*»|"[^"]*"|“[^”]*”/, '')
      next unless text.match?(MIDI_TERM)

      return :excluded if text.match?(MIDI_EXCLUSION) ||
        text.match?(/#{MIDI_TERM}[\s,:—-]*(?:не\s+(?:использу|применя|нуж|надо|добавля)|исключи|запрещ|отключи|off\b|disabled\b)/i)
      return :reference if text.match?(/#{MIDI_TERM}[ -]*(?:референс|reference)|(?:только|only).{0,30}(?:ориентир|reference)/i)
      return text.match?(MIDI_REQUEST) ? :reference : nil
    end
    nil
  end

  def request_key(ctx, brief, revision_key)
    return "revision:#{revision_key}" if revision_key
    id = ctx[:message_id]
    return unless ctx[:user_initiated] && id.is_a?(Integer) && id.positive?

    source = ctx[:song_brief_id]
    return "song-brief:#{source}" if source

    "#{id}:#{Digest::SHA256.hexdigest(JSON.generate(brief.sort))}"
  end

  def existing_receipt(task)
    Agent::TaskStatus.action_result(status: 'ok', found: true, tasks: [Agent::TaskStatus.serialize(task)])
  end

  def genre_correction(request)
    match = request.match(/(?:это|получилось|звучит)\s+не\s+(?<wanted>[^,.;!?]{2,40}),\s*а\s+(?:(?:какой-то|скорее)\s+)?(?<unwanted>[^,.;!?\n]{2,40})/i)
    return unless match

    wanted, unwanted = match.values_at(:wanted, :unwanted).map { |label| metal_genre(label) }
    [wanted, unwanted] if wanted && unwanted && wanted != unwanted
  end

  def metal_genre(label)
    name = label.strip.sub(/\A(?:no|без)\s+/i, '')
    METAL_GENRES.find { |pattern, _| pattern.match?(name) }&.last
  end

  def context_snapshot(ctx)
    rows = JSON.parse(ctx[:image_prompt_context].to_s)
    return '[]' unless rows.is_a?(Array)

    thread_id = ctx[:forum_thread_id]
    scoped_topic = ctx[:forum_chat] || !thread_id.nil?
    message_id = ctx[:message_id].to_i
    rows = rows.select do |row|
      row.is_a?(Hash) && (!scoped_topic || row['thread'] == thread_id) &&
        (!message_id.positive? || row['id'].to_i <= message_id)
    end
    reply = rows.find { |row| row['id'] == ctx[:reply_to_message_id] } if ctx[:reply_to_message_id]
    selected = []
    [reply, *rows.reverse].compact.uniq.each do |row|
      candidate = selected + [row]
      selected = candidate if JSON.generate(candidate).bytesize <= 8_000
    end
    JSON.generate(rows.select { |row| selected.include?(row) }.uniq)
  rescue JSON::ParserError
    '[]'
  end

  def enqueue(ctx, brief, revision_key: nil, prompt_context: '[]', model: brief[:model])
    title = brief[:title]
    keep_take = brief[:cover_source]
    if ctx[:verified_sources]
      brief[:verified_sources] = ctx[:verified_sources]
      brief[:verified_fact_refs] = ctx[:verified_fact_refs] if ctx[:verified_fact_refs]
      brief[:verified_request] = ctx[:verified_request] if ctx[:verified_request]
      brief[:verified_kind] = ctx[:verified_kind]
    end
    if !revision_key && (source_id = ctx[:song_brief_id])
      original = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: 'suno_generate')
                               .where('song_request_key LIKE ?', "#{Integer(source_id)}:%").order(:id).last
      return SunoSongBrief.existing_receipt(original) if original
    end
    key = SunoSongBrief.request_key(ctx, brief, revision_key)
    if key && (previous = BackgroundTask.find_by(chat_id: ctx[:chat_id], song_request_key: key))
      return SunoSongBrief.existing_receipt(previous)
    end
    role = ctx[:user]&.role
    if !ctx[:media_queue] && RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
      reply = RateLimiter.reply(ctx[:chat_id], 'suno', role: role)
      return Agent::ToolResult.action(status: :failed, action: 'compose_song',
        user_text: "#{reply} Повтори полный запрос на песню, когда освободится лимит.")
    end
    PendingAudioRequest.clear_for(ctx)
    task = BackgroundTask.enqueue_agent_media!(ctx, task_type: 'suno_generate', max_attempts: 60,
      song_request_key: key, params: brief.merge(prompt_context: prompt_context,
        forum_thread_id: ctx[:forum_thread_id], user_uid: ctx[:user]&.uid))
    return SunoSongBrief.existing_receipt(task) if key && !task.previously_new_record?

    label = title ? "Песня «#{title}»" : 'Песня'
    suffix = brief[:with_cover_art] == true ? ' (после песни придёт обложка)' : ''
    if keep_take
      suffix += ' Возьму выбранный дубль за основу. Suno может изменить аранжировку.'
    elsif brief[:score_cover]
      suffix += ' Передам партитуру в Suno как образец и пришлю оба дубля без обработки. Исполнение может отличаться от нот.'
    elsif brief[:midi] && !brief[:instrumental]
      suffix += ' Suno при работе с MIDI может изменить слова и ритм.'
    end
    suffix += ' Для MIDI выбрана V6_WILD.' if brief[:midi] && brief[:model] != model
    Agent::ToolResult.action(
      status: :queued, action: 'compose_song', task_id: task.id, task_type: task.task_type,
      phase: :queued, delivery: :pending,
      user_text: "#{label} поставлена в очередь генерации и скоро будет отправлена в чат#{suffix}"
    )
  end

  def source_song(ctx, message_id)
    rows = Message.where(chat_id: ctx[:chat_id])
    rows = rows.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_chat] || ctx[:forum_thread_id]
    target = rows.find_by(message_id: message_id, role: 'bot')
    Agent::SongRevision.source_for(ctx, rows, target) if target
  end
end

Agent::ToolRegistry.register(
  name: 'compose_song', effect: :paid,
  evidence_arguments: %w[theme lyrics chorus music_requirements revision_feedback title artist genre instrumental negative_tags midi_bars midi_bpm vocal_timing score_bars vocal_gender],
  description: 'Создаёт песню без исходного аудио или правит песню бота. Композитор пишет слова и партитуру. Не обещай точного исполнения. В lyrics и chorus только дословный текст пользователя. Передай все приёмы в music_requirements, главный — в vocal_timing. Для правки передай revision_feedback без копирования текста. Для вокала поверх записи используй add_vocals. ' + SUNO_LANGUAGE_RULE_RU,
  parameters: {
    'vocal_timing' => { type: 'string', enum: %w[standard meter_change tempo_change note_lengths dynamics phrase_sync fixed_backing],
      description: 'Для вокала выбирай и без упоминания MIDI. meter_change — смены размера, tempo_change — смены темпа или ritenuto, note_lengths — точные длительности и паузы, dynamics — динамика, phrase_sync — слова по тактам, fixed_backing — сохранить фонограмму или сменить только голос в песне бота. Иначе standard, включая один размер с BPM, смену жанра, инструментал, запрет MIDI, референс или variety.' },
    'theme'  => { type: 'string', description: 'Тема/идея, сюжет. После поиска включи проверенные факты.' },
    'lyrics' => { type: 'string', optional: true, description: 'По умолчанию пусто. Только полный дословный текст пользователя без изменений, повторов и разметки от себя.' },
    'chorus' => { type: 'string', optional: true, description: 'Дословный припев или заданная для него строка с исходной пунктуацией.' },
    'music_requirements' => { type: 'string', optional: true, description: 'Все заданные приёмы, включая запрошенные из исходника, кратко по-английски. Сохрани термины, порядок и место исполнения, тональность, лад, темп, размер, голос, инструменты, точные ноты, длительности и аккорды с регистром и повторами. Такты через |. Без текста, ударений, имён артистов и исключений. Для одного жанра пропусти. Блок Style/Стиль бот возьмёт сам.' },
    'score_bars' => { type: 'integer', minimum: 1, maximum: 256, optional: true,
      description: 'Точное заданное число тактов вокальной песни.' },
    'vocal_gender' => SUNO_VOCAL_GENDER_PARAM,
    'style_weight' => { type: 'number', optional: true, minimum: 0, maximum: 1, description: 'Вес стиля по запросу, до 2 знаков.' },
    'weirdness_constraint' => { type: 'number', optional: true, minimum: 0, maximum: 1, description: 'Экспериментальность по запросу, до 2 знаков.' },
    'variety' => { type: 'integer', optional: true, minimum: 0, maximum: 4, description: 'Разнообразие только по запросу.' },
    'midi_bpm' => { type: 'number', optional: true, minimum: 20, maximum: 400, description: 'Обязательно для midi_bars. Темп в четвертях в минуту.' },
    'midi_bars' => { type: 'array', items: { type: 'string' }, optional: true, maxItems: 64,
      description: 'Точная инструментальная партия или MIDI-референс. Для вокала только по явной просьбе о MIDI-референсе при standard. Референс несовместим с Max Mode, vocal_gender, style_weight, weirdness_constraint, variety. Элемент — такт, например "3/4 3 A3,C4,E4" или "@90 4/4 2+2 - | E4:3/8 G4:1/8 -:1/2". После размера группировка долей с суммой числителя, затем ноты аккорда с октавами или дефис. После | только заданная мелодия. Длительности в долях целой, по умолчанию доля знаменателя. Пауза — дефис с длительностью. Заполни такт ровно. @BPM до следующей смены, ritenuto замедляй сразу, возврат задай явно.' },
    'short_form' => { type: 'boolean', optional: true, description: 'Только по просьбе о джингле, фрагменте, кратком или редком вокале, одной частушке. В правке — только при явном сокращении.' },
    'instrumental' => { type: 'boolean', optional: true, description: 'true для нового трека без вокала. Пропусти lyrics и chorus.' },
    'revision_feedback' => { type: 'string', optional: true, description: 'При правке дословно передай замечания, примеры и что сохранить. Не придумывай ударения.' },
    'performance_only' => { type: 'boolean', description: 'true при правке только исполнения, аранжировки, разметки или произношения с сохранением всех слов по порядку. Иначе false.' },
    'revision_language_change' => { type: 'boolean', optional: true, description: 'Только явный перевод, смена языка или добавление иноязычных слов.' },
    'revision_source_message_id' => { type: 'integer', optional: true, description: 'ID исходной песни или текста бота. При ответе на песню пропусти это поле и routing.source.' },
    'negative_tags' => { type: 'string', description: SUNO_NEGATIVE_TAGS_DESC },
    'title'  => { type: 'string', optional: true, description: 'Только явно заданное название, дословно, включая правки и запись готового текста. Иначе пропусти.' },
    'artist' => { type: 'string', description: 'Имя исполнителя, которому подражают даже в одной партии, иначе пустая строка.' },
    'genre'  => { type: 'string', description: 'Жанр по-русски.' },
    'model'  => SUNO_MODEL_PARAM.merge(description: 'Только по явной просьбе. Для точных требований бот сам выбирает 6.1.'),
    'max_mode' => SUNO_MAX_MODE_PARAM,
    'with_cover_art' => { type: 'boolean', description: 'true только по просьбе добавить обложку.' },
  },
  handler: ->(args, ctx) {
    if ctx[:harness]
      brief = SunoSongBrief.harness_brief(args, ctx)
      next brief unless brief.is_a?(Hash)
      next SunoSongBrief.enqueue(ctx, brief)
    end

    revision = ctx[:song_revision]
    request = revision ? revision.fetch(:request) : ctx[:request_text].to_s
    instrumental = !revision && args['instrumental'] == true
    # A guided Cover uses custom lyrics. Only non-custom reference generation
    # requires an explicit request because Suno may rewrite the attachment.
    intent = SunoSongBrief.vocal_midi_intent(args, revision, ctx[:original_request_text], request) unless instrumental
    args = args.except('midi_mix', 'score_cover', 'midi_cues')
    timing = args['vocal_timing']
    feedback = args['revision_feedback'].to_s.presence unless revision
    source_id = args['revision_source_message_id'] || ctx[:reply_to_message_id]
    keep_take = !instrumental && timing == 'fixed_backing' && intent != :reference && (revision || source_id)
    source_id = ctx[:reply_to_message_id] if keep_take && ctx[:reply_to_message_id]
    # A router paraphrase can invent a pronunciation correction.
    feedback = request if !revision && request.present? && (feedback || args['performance_only'] == true || keep_take)
    source = revision&.dig(:source)
    source ||= SunoSongBrief.source_song(ctx, source_id) if feedback && source_id
    if feedback && !source
      next Agent::ToolResult.action(status: :failed, action: 'compose_song',
        user_text: 'Не нашёл исходный текст для правки. Ответь на нужную песню или её текст.')
    end
    if keep_take && !source&.dig('cover_source')
      next Agent::ToolResult.action(status: :failed, action: 'compose_song',
        user_text: 'Не удалось определить дубль. Ответь на конкретное аудио песни бота, чтобы сохранить музыку.')
    end
    if keep_take
      args = source.fetch('controls', {}).except('vocal_gender').merge(args.compact).except('midi_bars', 'midi_bpm')
      feedback = request if revision
    elsif !instrumental && intent != :excluded && (intent != :reference || timing == 'fixed_backing') && args['variety'].nil? &&
       %w[meter_change tempo_change note_lengths dynamics phrase_sync fixed_backing].include?(timing)
      # A sketch from the router cannot size a song whose words are still being composed.
      args = args.except('midi_bars', 'midi_bpm').merge('score_cover' => true)
    elsif !instrumental && intent != :reference
      args = args.except('midi_bars', 'midi_bpm')
    end
    unless ctx[:user_initiated] == false
      literal = SunoArrangement.explicit_style(args, request, ctx[:original_request_text])
    end
    requirements = literal || SunoArrangement.requirements(args, request, ctx[:original_request_text])
    inherited_gender = source.dig('controls', 'vocal_gender') if keep_take
    gender = SunoVoice.resolve(args, ctx, request: request, instrumental: instrumental, inherited: inherited_gender)
    args = args.merge('music_requirements' => requirements, 'vocal_gender' => gender)
    max_mode = args['max_mode'] == true
    requested = args['model'].to_s.strip.presence
    requested ||= SunoClient.match_model(source['submit_model'] || source['model']) if keep_take
    if !requested && (requirements.present? || args['midi_bars'] || args['score_cover'] == true)
      requested = SunoClient.match_model('V6_1')
    end
    model, model_error = SunoToolModel.resolve(requested, max_mode: max_mode)
    next model_error if model_error

    revision_key = revision && (revision[:offer_id] || ctx[:message_id])
    if revision_key && (previous = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: 'suno_generate')
                          .where("CASE WHEN json_valid(params) THEN json_extract(params, '$.revision_key') END = ?", revision_key).first)
      next SunoSongBrief.existing_receipt(previous)
    end
    genre = args['genre'].to_s.presence || 'рок'
    negative_tags = args['negative_tags'].to_s
    if (correction = SunoSongBrief.genre_correction(request))
      genre, unwanted_genre = correction
      tags = negative_tags.split(',').map(&:strip).reject do |tag|
        tag.empty? || SunoSongBrief.metal_genre(tag) == genre
      end
      negative_tags = (tags + [unwanted_genre]).uniq.join(', ')
    end
    required = literal || SunoArrangement.required_style(requirements, instrumental: instrumental)
    if required.length > SunoArrangement::MAX_STYLE_LENGTH || negative_tags.length > 1000
      next 'Сократи требования вместе с пометкой instrumental и исключения до 1000 символов каждое. Сохрани точные значения.'
    end
    prior_lyrics = source['lyrics'] if feedback
    chorus = args['chorus'].to_s.presence unless instrumental
    # A revision must not lock an agent-authored rewrite into every chorus.
    if prior_lyrics && chorus && ![request, ctx[:original_request_text], prior_lyrics].compact.any? { |text| text.include?(chorus) }
      chorus = nil
    end
    title = args['title'].to_s.strip.presence
    title = nil if title == 'Песня от 42FM' && ![request, ctx[:original_request_text]].compact.any? { |text| text.include?(title) }
    prompt_context = SunoSongBrief.context_snapshot(ctx)
    title ||= source&.dig('title').presence unless SunoSongBrief.rename?(request)
    title ||= SunoSongBrief.draft_title(ctx, args, prompt_context) unless revision || feedback || instrumental
    brief = {
      negative_tags: negative_tags,
      title: title,
      lyrics: ((revision&.fetch(:lyrics) || args['lyrics'].to_s.presence) unless instrumental || feedback),
      chorus: chorus,
      topic: args['theme'].to_s.strip.presence,
      request: request.presence,
      music_requirements: requirements.presence,
      instrumental: instrumental,
      revision_key: revision_key, prior_lyrics: prior_lyrics,
      revision_feedback: feedback,
      artist: args['artist'].to_s,
      genre: genre,
      with_cover_art: args['with_cover_art'] == true,
      # Exact allowed enum value (validated above), stored per task so
      # resubmits use the same model.
      model: model,
    }
    begin
      arrangement = SunoArrangement.options(args, instrumental: instrumental)
      if arrangement['midi'] && !SunoMidi::MODELS.include?(model)
        # Match the provider's automatic MIDI fallback and persist what will run.
        brief[:model] = SunoClient.match_model('V6_WILD')
        next 'MIDI поддерживают только V6_1, V6_1_WILD и V6_WILD.' unless brief[:model]
      end
      brief.merge!(arrangement.transform_keys(&:to_sym))
    rescue ArgumentError => error
      next error.message
    end
    if brief[:score_cover]
      brief[:vocal_timing] = timing
      brief[:score_bars] = args['score_bars'] if args['score_bars'].is_a?(Integer) && args['score_bars'].between?(1, 256)
    end
    brief[:explicit_style] = true if literal
    brief[:short_form] = true if args['short_form'] == true && !instrumental && !brief[:lyrics]
    if keep_take
      brief[:cover_source] = source.fetch('cover_source')
      brief[:source_style] = source['tags']
      brief[:artist] = source['artist'].to_s if brief[:artist].blank?
      brief[:genre] = source['genre'].presence || genre
    end
    brief[:performance_only] = true if prior_lyrics && (revision || args['performance_only'] == true)
    brief[:revision_language_change] = true if prior_lyrics && args['revision_language_change'] == true
    brief[:max_mode] = true if max_mode
    SunoSongBrief.enqueue(ctx, brief, revision_key: revision_key, prompt_context: prompt_context, model: model)
  }
)
