require_relative 'agent_event_handler'
require_relative '../agent_v2'
require_relative '../radio'

# Reuse event delivery checkpoints, but never run with a synthetic event identity.
class AgentWakeupHandler < AgentEventHandler
  def call(task, api)
    return :waiting if task.run_at && task.run_at > Time.now
    return :done unless task.status == 'pending'

    super
  end

  private

  def cached_or_generated_reply(task, api, params, *)
    scope = BackgroundTask.where(id: task.id, status: 'pending')
    options = AgentV2::Wakeup.authorized_request(task)
    unless options || params['reply_receipt']
      scope.update_all(status: 'cancelled', lifecycle_phase: 'cancelled')
      return [nil, false]
    end
    return [params['reply_text'], false] if params['reply_text']

    # Only the first worker may resume. A crash after this point must never
    # replay an action, even if a provider or Telegram receipt was lost.
    unless scope.where('run_at <= ?', Time.now).update_all(run_at: nil).positive?
      return [nil, false] unless task.run_at.nil?

      job = BackgroundTask.agent_media_for_message(task.chat_id, params['origin_message_id']).first
      text = job ? "По запросу уже есть задача ##{job.id}." : 'Таймер прерван. Повтори запрос, если он ещё актуален.'
    end
    unless text
      restored = AgentV2::Wakeup.restore(options, task, api)
      if restored
        runner = AgentV2::Engine.new(**restored)
        text = runner.telegram_answer(runner.run)
      else
        text = 'Не удалось загрузить исходное фото. Повтори запрос ответом на фото.'
      end
    end
    unless scope.exists? && AgentV2::Wakeup.authorized_request(task)
      scope.update_all(status: 'cancelled', lifecycle_phase: 'cancelled')
      return [nil, false]
    end
    if task.image_retry_key
      job = BackgroundTask.agent_media_for_message(task.chat_id, params['origin_message_id']).find_by(image_retry_key: task.image_retry_key)
      text = nil if job && text == ImageJobStatus.queue_confirmation(job.id) && ImageJobStatus.publish(job, api)
    end
    if text.blank? || text.strip == '(skip)'
      task.mark_done!(replied: false)
      return [nil, false]
    end

    params['reply_text'] = text
    task.update!(params: params.to_json)
    [text, false]
  end
end

TaskRunner.register('agent_wakeup', AgentWakeupHandler)
