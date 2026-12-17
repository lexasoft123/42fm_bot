require 'json'
require 'digest'
require_relative 'task_status'
require_relative '_suno_title'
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
  description: 'Генерирует новый трек через Suno AI. Просьба спеть готовые слова под заданный аккомпанемент без исходного аудио — это compose_song с lyrics. Для вокала поверх существующей записи используй add_vocals. Заполни тему и передай точные музыкальные требования отдельным полем. Для точных требований автоматически выбирается V6_1. Не обещай точное воспроизведение партитуры. Композитор напишет текст. Для песни по результатам поиска передай в theme конкретные проверенные факты и события для куплетов. Если пользователь дал только припев, передай его через chorus; если дал полный текст для дословного исполнения, передай lyrics. Для исполнения приёмов из текста перечисли в music_requirements также конкретные размеры, длительности и смены темпа. Если меняется только исполнение или произношение, обязательно передай performance_only=true. При замене голоса в готовой песне бота оставь музыку выбранного дубля через vocal_timing=fixed_backing, даже когда просят просто другой голос. Опиши желаемый тембр и манеру в music_requirements. При правке песни передай revision_source_message_id и revision_feedback, не копируй старый текст в lyrics. Не сочиняй lyrics или chorus за композитора. Когда просят применить приёмы из исходной песни, извлеки их из текста и передай в music_requirements. Если надо исполнить смены размера, заданные длительности, динамику или смены темпа (включая ritenuto), задай соответствующий vocal_timing. Партитуру построит композитор по готовому тексту. Это относится и к правке песни. Не жди упоминания MIDI и не проси расписать такты. Для музыки без вокала установи instrumental=true. Если пользователь просит обложку, установи with_cover_art=true. ' + SUNO_LANGUAGE_RULE_RU,
  parameters: {
    'vocal_timing' => { type: 'string', enum: %w[standard meter_change tempo_change note_lengths dynamics phrase_sync fixed_backing],
      description: 'Какое требование к ритму нужно исполнить? standard по умолчанию, в том числе для одного размера с любым BPM, стиля, аккордов, инструментала, упоминания ритма только как темы, запрета MIDI, чистого референса или variety. Для вокальной песни выбери meter_change при смене размера, tempo_change при смене темпа или ritenuto, note_lengths для точных длительностей и пауз, dynamics для исполнительских указаний громкости (pp, ff, crescendo, diminuendo), phrase_sync для привязки слов к тактам, fixed_backing для смены только вокала в готовой песне бота или просьбы сохранить фонограмму как можно ближе к образцу. Для смены жанра или аранжировки с теми же словами выбирай standard. Совпадение слов не требует fixed_backing. При правке учитывай приёмы из текста, если просят их исполнить. Выбери одно главное, перечисли все в music_requirements. Композитор построит партию сам.' },
    'theme'  => { type: 'string', description: 'Тема/идея песни, о чём она и какой сюжет просит пользователь.' },
    'lyrics' => { type: 'string', optional: true, description: 'Оставляй пустым по умолчанию. Только полный дословный текст пользователя для исполнения без изменений. Не добавляй повторы и разметку. Отдельный припев передавай через chorus.' },
    'chorus' => { type: 'string', optional: true, description: 'Дословный припев или строка, которую пользователь просит включить в припев. Сохрани язык, порядок слов и пунктуацию.' },
    'music_requirements' => { type: 'string', optional: true, description: 'Только музыка. Не расставляй ударения и не переписывай слова в этом поле. Явно заданные музыкальные требования: тональность, лад, точные ноты, аккорды, темп, размер, инструменты и голос. Только фактические требования пользователя, кратко на английском. Сохрани точные названия музыкальных приёмов на языке оригинала (итальянские термины — латиницей), их порядок и место исполнения. Явный блок Style: или Стиль: бот берёт из запроса дословно. Не пересказывай его. Даже одну тональность вынеси из темы в music_requirements («в си миноре» → «B minor»). Пропусти при запросе только жанра. Не придумывай голос, темп, жанр или структуру. Перепиши все аккорды дословно, включая последний повтор тоники, в исходном регистре и с точными длительностями. Без расчётов и объяснений. Такты через |. Имена исполнителей укажи только в artist, здесь опиши звук и технику исполнения. Исключения только в negative_tags.' },
    'score_bars' => { type: 'integer', minimum: 1, maximum: 256, optional: true,
      description: 'Только если задано точное общее число тактов для песни с вокалом.' },
    'vocal_gender' => SUNO_VOCAL_GENDER_PARAM,
    'style_weight' => { type: 'number', optional: true, minimum: 0, maximum: 1, description: 'Вес стиля, до 2 знаков. Только по прямому указанию.' },
    'weirdness_constraint' => { type: 'number', optional: true, minimum: 0, maximum: 1, description: 'Экспериментальность, до 2 знаков. Только по прямому указанию.' },
    'variety' => { type: 'integer', optional: true, minimum: 0, maximum: 4, description: 'Разнообразие от 0 до 4, только по прямому указанию.' },
    'midi_bpm' => { type: 'number', optional: true, minimum: 20, maximum: 400, description: 'Для midi_bars обязательно. Четвертей в минуту. 72 пунктирных четверти = 108 четвертей.' },
    'midi_bars' => { type: 'array', items: { type: 'string' }, optional: true, maxItems: 64,
      description: 'Вместе с midi_bpm для MIDI-референса или точной инструментальной партии. Для вокала только по явной просьбе о MIDI-референсе, при любом vocal_timing кроме standard пропусти. lyrics и chorus допустимы, передай их дословно. До 64 тактов для референса. Без Max Mode, vocal_gender, style_weight, weirdness_constraint и variety для референса. В music_requirements передай музыкальные требования обычным языком, без синтаксиса MIDI. Один элемент массива = один такт. Формат: размер, группировка (сумма равна числителю, по умолчанию сам числитель), ноты аккорда через запятую, затем при наличии мелодия через |. Раскрой каждый аккорд в ноты с октавами (Am → A3,C4,E4). Не сочиняй мелодию к аккордам. Нет аккорда — поставь дефис перед |. Нота без длительности равна доле знаменателя. После двоеточия — доля целой ноты (половинная 1/2, четверть 1/4, восьмая 1/8, шестнадцатая 1/16, четверть с точкой 3/8, половинная с точкой 3/4). Пауза — дефис с длительностью. Сумма равна такту. Начальный темп в midi_bpm. Для смены темпа ставь @BPM перед размером, он действует до следующей смены. Пример ["3/4 3 A3,C4,E4","@90 4/4 2+2 - | E4:3/8 G4:1/8 -:1/2","@120 4/4 4 C3,E3,G3"]. Для ritenuto сразу задай медленный темп, при возврате укажи исходный.' },
    'short_form' => { type: 'boolean', optional: true, description: 'Только если запрошен короткий текст, джингл, фрагмент, одна частушка или редкие вокальные фразы. При правке только по просьбе сократить текст или убрать строки или секции. По умолчанию полная песня, в том числе для быстрого панка.' },
    'instrumental' => { type: 'boolean', optional: true, description: 'true только для нового трека без вокала, не указывай lyrics или chorus.' },
    'revision_feedback' => { type: 'string', optional: true, description: 'Что пользователь хочет поправить в прежнем тексте и какие строки или секции сохранить дословно. Передай просьбу и примеры пользователя. Точно цитируй замечания пользователя, не придумывай собственные варианты ударений. При просьбе применить приёмы исходника прочти его, передай смены метра, длительности и ritenuto в music_requirements и выбери vocal_timing.' },
    'performance_only' => { type: 'boolean', description: 'По умолчанию false. При правке только исполнения, аранжировки, разметки или ударений укажи true. Все слова должны остаться в исходном порядке.' },
    'revision_language_change' => { type: 'boolean', optional: true, description: 'Только при явной просьбе перевести прежний текст, сменить язык или добавить иноязычные слова. Не для ударений или ремарок.' },
    'revision_source_message_id' => { type: 'integer', optional: true, description: 'ID сообщения с песней или текстом бота, если пользователь просит переработать эту песню. При прямом ответе на песню пропусти это поле и routing.source. Бот сам получит дубль и слова по reply.' },
    'negative_tags' => { type: 'string', description: SUNO_NEGATIVE_TAGS_DESC },
    'title'  => { type: 'string', optional: true, description: 'Только название, явно заданное пользователем. Сохрани заданное название при переписывании и записи ранее написанного текста. Передай его дословно. Если название не задано или просят придумать его, пропусти title. Композитор сам назовёт трек. Тема, слова припева и описание стиля сами по себе не задают название.' },
    'artist' => { type: 'string', description: 'Укажи референс исполнителя также при подражании одной партии, например гитаре. В music_requirements опиши технику без имени (e.g. "Rammstein", "Цой"). Пустая строка если не указан.' },
    'genre'  => { type: 'string', description: 'Жанр на русском (e.g. "рок", "метал", "рэп")' },
    'model'  => SUNO_MODEL_PARAM.merge(description: 'Только по прямой просьбе. При точных музыкальных требованиях бот сам выберет 6.1, в остальных случаях 6.1 Wild.'),
    'max_mode' => SUNO_MAX_MODE_PARAM,
    'with_cover_art' => { type: 'boolean', description: 'true если пользователь хочет ещё и обложку. После доставки песни автоматически создастся задача на cover_art (отдельный rate-limit не тратится сверх «suno», но если бакет уже исчерпан в момент чейна — обложка тихо пропустится).' },
  },
  handler: ->(args, ctx) {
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
    if ctx[:verified_sources]
      brief[:verified_sources] = ctx[:verified_sources]
      brief[:verified_fact_refs] = ctx[:verified_fact_refs] if ctx[:verified_fact_refs]
      brief[:verified_request] = ctx[:verified_request] if ctx[:verified_request]
      brief[:verified_kind] = ctx[:verified_kind]
    end
    if !revision_key && (source_id = ctx[:song_brief_id])
      original = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: 'suno_generate')
                               .where('song_request_key LIKE ?', "#{Integer(source_id)}:%").order(:id).last
      next SunoSongBrief.existing_receipt(original) if original
    end
    key = SunoSongBrief.request_key(ctx, brief, revision_key)
    if key && (previous = BackgroundTask.find_by(chat_id: ctx[:chat_id], song_request_key: key))
      next SunoSongBrief.existing_receipt(previous)
    end
    role = ctx[:user]&.role
    if RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
      reply = RateLimiter.reply(ctx[:chat_id], 'suno', role: role)
      next Agent::ToolResult.action(status: :failed, action: 'compose_song',
        user_text: "#{reply} Повтори полный запрос на песню, когда освободится лимит.")
    end
    PendingAudioRequest.clear_for(ctx)
    task = BackgroundTask.enqueue_agent_media!(ctx, task_type: 'suno_generate', max_attempts: 60,
      song_request_key: key, params: brief.merge(prompt_context: prompt_context,
        forum_thread_id: ctx[:forum_thread_id], user_uid: ctx[:user]&.uid))
    next SunoSongBrief.existing_receipt(task) if key && !task.previously_new_record?

    label = title ? "Песня «#{title}»" : 'Песня'
    suffix = args['with_cover_art'] == true ? ' (после песни придёт обложка)' : ''
    if keep_take
      suffix += ' Возьму выбранный дубль за основу. Suno может изменить аранжировку.'
    elsif brief[:score_cover]
      suffix += ' Передам партитуру в Suno как образец и пришлю оба дубля без обработки. Исполнение может отличаться от нот.'
    elsif brief[:midi] && !instrumental
      suffix += ' Suno при работе с MIDI может изменить слова и ритм.'
    end
    suffix += ' Для MIDI выбрана V6_WILD.' if brief[:midi] && brief[:model] != model
    Agent::ToolResult.action(
      status: :queued, action: 'compose_song', task_id: task.id, task_type: task.task_type,
      phase: :queued, delivery: :pending,
      user_text: "#{label} поставлена в очередь генерации и скоро будет отправлена в чат#{suffix}"
    )
  }
)
