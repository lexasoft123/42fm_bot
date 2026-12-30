# Explicit retries can reuse an upload belonging to the same requester and
# topic. An accepted task with unresolved delivery is never a generation retry.
module SunoRetry
  module_function

  def resolve(args, ctx, type)
    return unless args.key?('retry_of_task_id')

    id = args['retry_of_task_id']
    uid = ctx[:user]&.uid
    denied = [nil, nil, 'Нет доступной неудавшейся задачи — повторять нечего.']
    return denied unless id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    return denied unless uid.is_a?(Integer) && uid.positive? && ctx[:user_initiated] != false
    return denied if ctx[:requester_uid] && ctx[:requester_uid] != uid

    jobs = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: type)
    source = jobs.find_by(id: id, status: 'failed')
    return denied unless source && source.params_hash['user_uid'] == uid &&
                         source.params_hash['forum_thread_id'] == ctx[:forum_thread_id]
    return denied unless source.params_hash['upload_file_id'].present? || source.params_hash['upload_url'].present?
    return denied if args['upload_url'].present? && args['upload_url'] != source.params_hash['upload_url']

    # Keep one lineage even when a user refers to a failed retry by its own ID.
    root = source.params_hash['retry_root_id'] || source.params_hash['retry_of_task_id'] || id
    attempts = jobs.where("CASE WHEN json_valid(params) THEN COALESCE(json_extract(params, '$.retry_root_id'), json_extract(params, '$.retry_of_task_id')) END = ?", root)
    prior = attempts.order(id: :desc).first
    if prior && %w[pending done].include?(prior.status)
      state = prior.status == 'done' ? 'уже сделан' : 'уже в работе'
      return [nil, nil, "Повтор task ##{id} #{state} (task ##{prior.id}) — второй раз не запускаю."]
    end
    if uncertain?(source) || (prior && uncertain?(prior))
      return [nil, nil, 'Результат запуска или доставки не подтверждён. Повторный запуск может списать кредиты.']
    end

    # The unique song_request_key also covers two competing requests that saw
    # the same failed attempt before either inserted its successor.
    [source, "audio-retry:#{root}:#{prior&.id || root}", nil, root]
  end

  def uncertain?(job)
    params = job.params_hash
    reason = job.result_hash['error']
    return true if params['submit_in_flight'] || reason == 'submit_outcome_unknown'
    return true if params['delivery_receipt'] || params['delivery_result'] || job.delivery_status == 'delivered'

    job.external_id.present? && !%w[suno_failed suno_source_rejected].include?(reason)
  end
end
