require 'json'
require_relative '_suno_language_rule'
require_relative '../../pending_audio_request'

module SunoSongBrief
  module_function

  METAL_GENRES = {
    /\A(?:х[еэ]ви[ -]*метал{1,2}|heavy[ -]+metal)\z/i => 'heavy metal',
    /\A(?:пау[еэ]р[ -]*метал{1,2}|power[ -]+metal)\z/i => 'power metal'
  }.freeze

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
    message_id = ctx[:message_id].to_i
    rows = rows.select do |row|
      row.is_a?(Hash) && (!thread_id || row['thread'] == thread_id) &&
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

  def source_lyrics(ctx, message_id)
    scope = Message.where(chat_id: ctx[:chat_id], role: 'bot')
    scope = scope.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_thread_id]
    source = scope.find_by(message_id: message_id)
    return unless source

    external_id = source.bg_task_external_id.presence
    external_id ||= scope.find_by(message_id: source.reply_to_message_id)&.bg_task_external_id if source.reply_to_message_id
    return unless external_id

    task = BackgroundTask.find_by(chat_id: ctx[:chat_id], external_id: external_id,
                                  task_type: 'suno_generate', status: 'done')
    task&.params_hash&.fetch('lyrics', nil).presence
  end
end

Agent::ToolRegistry.register(
  name: 'compose_song',
  description: 'Генерирует песню через Suno AI. Заполни тему и передай точные музыкальные требования отдельным полем. Композитор напишет текст. Если пользователь дал только припев, передай его через chorus; если дал полный текст для дословного исполнения, передай lyrics. При переработке старой песни укажи источник и замечания пользователя. Для музыки без вокала установи instrumental=true. Если пользователь просит обложку, установи with_cover_art=true. ' + SUNO_LANGUAGE_RULE_RU,
  parameters: {
    'theme'  => { type: 'string', description: 'Тема/идея песни, о чём она и какой сюжет просит пользователь.' },
    'lyrics' => { type: 'string', optional: true, description: 'Оставляй пустым по умолчанию. Только полный дословный текст пользователя для исполнения без изменений. Отдельный припев передавай через chorus.' },
    'chorus' => { type: 'string', optional: true, description: 'Дословный припев или строка, которую пользователь просит включить в припев. Сохрани язык, порядок слов и пунктуацию.' },
    'music_requirements' => { type: 'string', optional: true, description: 'Явно заданные музыкальные требования: тональность, лад, точные ноты, аккорды, темп, размер, инструменты и голос. Передай конкретные значения пользователя без округления и домыслов.' },
    'instrumental' => { type: 'boolean', optional: true, description: 'true только для нового трека без вокала, не указывай lyrics или chorus.' },
    'revision_feedback' => { type: 'string', optional: true, description: 'Что пользователь хочет поправить в прежнем тексте и какие строки или секции сохранить дословно.' },
    'revision_source_message_id' => { type: 'integer', optional: true, description: 'ID сообщения с песней или текстом бота, если пользователь просит переработать эту песню. Для прямого ответа используется reply автоматически.' },
    'negative_tags' => { type: 'string', description: SUNO_NEGATIVE_TAGS_DESC },
    'title'  => { type: 'string', description: 'Название песни' },
    'artist' => { type: 'string', description: 'Исполнитель/группа, если песня в их стиле (e.g. "Rammstein", "Цой"). Пустая строка если не указан.' },
    'genre'  => { type: 'string', description: 'Жанр на русском (e.g. "рок", "метал", "рэп")' },
    'model'  => SUNO_MODEL_PARAM,
    'with_cover_art' => { type: 'boolean', description: 'true если пользователь хочет ещё и обложку. После доставки песни автоматически создастся задача на cover_art (отдельный rate-limit не тратится сверх «suno», но если бакет уже исчерпан в момент чейна — обложка тихо пропустится).' },
  },
  handler: ->(args, ctx) {
    model, model_error = SunoToolModel.resolve(args['model'])
    next model_error if model_error

    role = ctx[:user]&.role
    if RateLimiter.exceeded?(ctx[:chat_id], 'suno', role: role)
      reply = RateLimiter.reply(ctx[:chat_id], 'suno', role: role)
      next Agent::ToolResult.action(status: :failed, action: 'compose_song',
        user_text: "#{reply} Повтори полный запрос на песню, когда освободится лимит.")
    end
    request = ctx[:request_text].to_s
    genre = args['genre'].to_s.presence || 'рок'
    negative_tags = args['negative_tags'].to_s
    if (correction = SunoSongBrief.genre_correction(request))
      genre, unwanted_genre = correction
      tags = negative_tags.split(',').map(&:strip).reject do |tag|
        tag.empty? || SunoSongBrief.metal_genre(tag) == genre
      end
      negative_tags = (tags + [unwanted_genre]).uniq.join(', ')
    end
    instrumental = args['instrumental'] == true
    revision_feedback = args['revision_feedback'].to_s.presence
    revision_source_id = args['revision_source_message_id'] || ctx[:reply_to_message_id]
    prior_lyrics = SunoSongBrief.source_lyrics(ctx, revision_source_id) if revision_feedback && revision_source_id
    if revision_feedback && !prior_lyrics
      next Agent::ToolResult.action(status: :failed, action: 'compose_song',
        user_text: 'Не нашёл исходный текст для правки. Ответь на нужную песню или её текст.')
    end
    title = args['title'].to_s.presence || 'Песня от 42FM'
    PendingAudioRequest.clear_for(ctx) # a task is being created — the follow-up is moot
    task = BackgroundTask.enqueue_agent_media!(ctx,
      task_type: 'suno_generate',
      max_attempts: 60,
      params: { negative_tags: negative_tags,
                title: title,
                lyrics: instrumental || revision_feedback ? nil : args['lyrics'].to_s.presence,
                chorus: instrumental ? nil : args['chorus'].to_s.presence,
                topic: args['theme'].to_s.strip.presence,
                request: request.presence,
                music_requirements: args['music_requirements'].to_s.presence,
                instrumental: instrumental,
                prior_lyrics: prior_lyrics,
                revision_feedback: revision_feedback,
                prompt_context: SunoSongBrief.context_snapshot(ctx),
                artist: args['artist'].to_s,
                genre: genre,
                with_cover_art: args['with_cover_art'] == true,
                # Exact allowed enum value (validated above), stored per task so
                # resubmits use the same model.
                model: model,
                forum_thread_id: ctx[:forum_thread_id],
                user_uid: ctx[:user]&.uid }
    )
    suffix = args['with_cover_art'] == true ? ' (после песни придёт обложка)' : ''
    Agent::ToolResult.action(
      status: :queued, action: 'compose_song', task_id: task.id, task_type: task.task_type,
      phase: :queued, delivery: :pending,
      user_text: "Песня «#{title}» поставлена в очередь генерации и скоро будет отправлена в чат#{suffix}"
    )
  }
)
