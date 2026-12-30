require_relative '../suno_client'
require_relative 'task_delivery_errors'

# One accepted provider job per local task. Only pre-POST errors and
# documented, explicit rejections can safely release a submission claim.
module SunoSubmission
  MAX_SUBMIT_FAILURES = 3
  UNKNOWN_NOTICE = 'Suno не подтвердил запуск задачи. Повторный запуск может списать кредиты.'.freeze

  private

  def unresolved_suno_submission?(task)
    params = task.params_hash
    # Older workers could clear the provider ID after a successful POST.
    !task.external_id && (params['submit_in_flight'] || params['generation_retries'].to_i.positive?)
  end

  def submit_suno_once(task, api, prefix: '')
    params = task.params_hash
    return unknown_suno_submit(task) if unresolved_suno_submission?(task)

    claimed = params.merge('submit_in_flight' => true).to_json
    scope = BackgroundTask.where(id: task.id, status: 'pending', external_id: nil, params: task.params)
    # BackgroundTask memoizes params_hash even across reload. Check the
    # stored marker too, including a stale worker that just reloaded the row.
    scope = scope.where("json_extract(params, '$.submit_in_flight') IS NULL")
    return :waiting unless scope.update_all(params: claimed, updated_at: Time.now).positive?

    params['submit_in_flight'] = true
    task.reload
    begin
      provider_id = yield
    rescue StandardError => e
      return handle_suno_rejection(task, api, prefix, e)
    end
    return unknown_suno_submit(task) unless provider_id.is_a?(String) && provider_id.present?

    params.delete('submit_in_flight')
    task.update!(external_id: provider_id, params: params.to_json)
    :pending
  end

  def handle_suno_rejection(task, api, prefix, error)
    code = error.code if error.is_a?(SunoClient::SubmitError)
    permanent = error.is_a?(SunoClient::UnsupportedOptions) || SunoClient::PERMANENT_SUBMIT_CODES.include?(code)
    safe_retry = SunoClient::RETRYABLE_SUBMIT_CODES.include?(code) || TaskDeliveryErrors.pre_send_connection_error?(error)
    return unknown_suno_submit(task) unless permanent || safe_retry

    params = task.params_hash
    params.delete('submit_in_flight')
    unless permanent
      params['submit_failures'] = params.fetch('submit_failures', 0) + 1
      if params['submit_failures'] < MAX_SUBMIT_FAILURES
        task.mark_retrying!(params: params.to_json)
        return :pending
      end
    end

    # Clear the marker only together with the terminal state.
    task.params = params.to_json
    reason = permanent ? 'submit_rejected' : 'submit_failed_after_retries'
    mark_failed_and_notify(task, api, prefix + reason, error_detail: error.message)
    :failed
  end

  def unknown_suno_submit(task)
    queue_terminal_suno_notice(task, 'submit_outcome_unknown', UNKNOWN_NOTICE)
    :failed
  end

  def queue_terminal_suno_notice(task, reason, text)
    BackgroundTask.transaction do
      scope = BackgroundTask.where(id: task.id, status: 'pending')
      scope = scope.where(external_id: nil) if reason == 'submit_outcome_unknown'
      next unless scope.update_all('updated_at = updated_at').positive?

      task.mark_failed!(reason)
      BackgroundTask.create!(task_type: 'failure_notice', chat_id: task.chat_id,
        parent_task_id: task.id, max_attempts: 5,
        params: { text: text, parent_task_id: task.id, parent_task_type: task.task_type,
                  forum_thread_id: task.params_hash['forum_thread_id'] }.compact.to_json)
    end
    TaskRunner.wake
  end
end
