Agent::ToolRegistry.register(
  name: 'load_messages', effect: :read,
  description: 'История текущего чата и темы. Для пропущенной реплики возьми её id и around. Для более ранних сообщений — before от первого видимого id или текущего запроса. Для старых фото и клипов начни от текущего запроса с соответствующим фильтром.',
  parameters: {
    'anchor_id' => { type: 'integer', description: 'Telegram message_id' },
    'direction' => { type: 'string', description: 'before (по умолчанию), after, around', optional: true },
    'count' => { type: 'integer', description: '1–50, по умолчанию 10', optional: true },
    'photos_only' => { type: 'boolean', description: 'Только с фото', optional: true },
    'videos_only' => { type: 'boolean', description: 'Только с видео', optional: true },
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
