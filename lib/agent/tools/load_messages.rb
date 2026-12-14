Agent::ToolRegistry.register(
  name: 'load_messages', effect: :read,
  description: 'Загружает окно сообщений из истории чата относительно message_id. direction: "before" — раньше анкера, "after" — позже, "around" — вокруг. Для поиска старых изображений и клипов начни с ID текущего запроса, direction="before", photos_only=true для фото или videos_only=true для клипов. У найденных сообщений есть id, подпись и автор. Фото можно открыть через view_image. Результат остаётся в текущем чате и теме.',
  parameters: {
    'anchor_id' => { type: 'integer', description: 'Telegram message_id, относительно которого загрузить историю' },
    'direction' => { type: 'string',  description: 'before | after | around (по умолчанию before)', optional: true },
    'count'     => { type: 'integer', description: 'Сколько сообщений вернуть (1–50, по умолчанию 10)', optional: true },
    'photos_only' => { type: 'boolean', description: 'Вернуть только сообщения с сохранённым изображением.', optional: true },
    'videos_only' => { type: 'boolean', description: 'Вернуть только сообщения с сохранённым видео.', optional: true },
  },
  handler: ->(args, ctx) {
    anchor_id = args['anchor_id'].to_i
    direction = %w[before after around].include?(args['direction']) ? args['direction'] : 'before'
    count     = args['count'].to_i
    count     = count < 1 ? 10 : [count, 50].min

    anchor = Message.where(chat_id: ctx[:chat_id], message_id: anchor_id)
    scoped_topic = ctx[:forum_chat] || !ctx[:forum_thread_id].nil?
    anchor = anchor.where(message_thread_id: ctx[:forum_thread_id]) if scoped_topic
    anchor_ts, anchor_row_id = anchor.pick(:created_at, :id)
    unless anchor_ts
      next "Сообщение с id=#{anchor_id} не найдено в базе — возможно это картинка/аудио/стикер без сохранённого текста, или сообщение пришло до того как бот начал сохранять message_id. Посмотри ближайшие сообщения в контексте по времени."
    end

    scope = Message.left_outer_joins(:user)
      .select(ChatContext::SELECT_COLS + ', messages.created_at')
      .where(chat_id: ctx[:chat_id])
    scope = scope.where(message_thread_id: ctx[:forum_thread_id]) if scoped_topic
    scope = scope.where.not(attachment_photo_file_id: [nil, '']) if args['photos_only'] == true
    scope = scope.where.not(attachment_video_file_id: [nil, '']) if args['videos_only'] == true

    rows = case direction
    when 'before'
      scope.where('(messages.created_at, messages.id) < (?, ?)', anchor_ts, anchor_row_id).order('messages.created_at DESC, messages.id DESC').limit(count).reverse
    when 'after'
      scope.where('(messages.created_at, messages.id) > (?, ?)', anchor_ts, anchor_row_id).order('messages.created_at ASC, messages.id ASC').limit(count).to_a
    when 'around'
      half = count / 2
      anchor_row = scope.where(message_id: anchor_id).first
      before = scope.where('(messages.created_at, messages.id) < (?, ?)', anchor_ts, anchor_row_id).order('messages.created_at DESC, messages.id DESC').limit(half).reverse
      after  = scope.where('(messages.created_at, messages.id) > (?, ?)', anchor_ts, anchor_row_id).order('messages.created_at ASC, messages.id ASC').limit(count - half - 1).to_a
      [*before, anchor_row, *after].compact
    end

    next 'Нет сообщений в выбранном диапазоне' if rows.empty?
    rows.map { |r| ChatContext.serialize_msg(r) }.to_json
  }
)
