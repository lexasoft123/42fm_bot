# Resolve the exact user-selected asset. A provider ID alone is not a
# capability. Require a completed job in the request's chat and topic.
module SunoSource
  TYPES = %w[suno_generate suno_add_vocals suno_cover_audio].freeze
  DESCRIPTIONS = {
    'cover_art' => 'Две PNG-обложки для готовой песни бота в этой теме. Нужен ответ на песню или suno_task_id.',
    'convert_to_wav' => 'Экспорт готовой песни бота в WAV. Нужен ответ на конкретный дубль или suno_task_id с номером дубля.',
    'separate_vocals' => 'Разделяет исходную запись без перегенерации. Используй вложение, ответ на конкретный дубль, ссылку пользователя или явный источник из этой темы. stems в 5 раз дороже, только по явной просьбе обо всех дорожках.'
  }.freeze

  module_function

  def message(ctx, id)
    return unless id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    return if ctx[:message_id] && id >= ctx[:message_id]

    rows = Message.where(chat_id: ctx[:chat_id], message_id: id)
    rows = rows.where(message_thread_id: ctx[:forum_thread_id]) if ctx[:forum_chat] || ctx[:forum_thread_id]
    rows.first
  end

  def song(args, ctx, id: ctx[:reply_to_message_id])
    external = args['suno_task_id'].to_s.strip.presence
    if id
      row = message(ctx, id)
      return unless row&.role == 'bot' && !row.forwarded && row.bg_task_external_id.present?
      return if external && row.bg_task_external_id != external

      external = row.bg_task_external_id
    end
    return unless external

    BackgroundTask.where(chat_id: ctx[:chat_id], task_type: TYPES, status: 'done', external_id: external)
                  .where("CASE WHEN json_valid(params) THEN json_extract(params, '$.forum_thread_id') END IS ?", ctx[:forum_thread_id])
                  .first
  end

  def clip(args, ctx, id: ctx[:reply_to_message_id])
    job = song(args, ctx, id: id)
    return unless job
    params = job.params_hash
    receipts = Array(params['delivery_receipt'])
    selected = receipts.index { |item| item['message_id'] == id } if id
    return if id && receipts.any? && !selected
    return if selected && args['clip_index'] && args['clip_index'] != selected + 1

    index = selected ? selected + 1 : args['clip_index']
    results = Array(params['delivery_result'])
    index ||= 1 if results.one? || job.task_type == 'suno_add_vocals'
    return unless [1, 2].include?(index) && (results.empty? || index <= results.size)

    [job, index]
  end
end
