require 'timeout'
require_relative 'telegram_reply_receipts'
require_relative 'task_handlers/image_failure_notice'
require_relative 'task_handlers/task_delivery_errors'

# Keeps the acknowledgement for an interactive image job current in Telegram.
# A nil message ID uses legacy delivery. Zero is unsent, and -1 reserves a
# send whose outcome may become ambiguous. Edits always use an acknowledged ID.
module ImageJobStatus
  TIMEOUT = 2
  SYNC_BATCH = 5
  VERSION_SQL = "(status || '/' || lifecycle_phase || '/' || delivery_status)".freeze
  EDIT_LOCK = Mutex.new

  module_function

  def queue_confirmation(task_id)
    "Задача ##{task_id} поставлена в очередь."
  end

  def publish(task, api, thread_id: nil)
    return false unless task.telegram_status_message_id && api.respond_to?(:sendMessage)
    return true unless task.telegram_status_message_id.zero?

    scope = BackgroundTask.where(id: task.id, task_type: 'image_generate')
    claimed = scope.where(telegram_status_message_id: 0).update_all(telegram_status_message_id: -1).positive?
    return !scope.pick(:telegram_status_message_id).nil? unless claimed

    task.reload
    origin = task.params_hash.fetch('origin_message_id')
    thread_id ||= task.params_hash['forum_thread_id']
    if !thread_id && task.chat_id.positive?
      thread_id = Message.where(chat_id: task.chat_id, message_id: origin, role: 'user').pick(:message_thread_id)
    end
    text = status_text(task)
    target = { chat_id: task.chat_id, text: text,
               reply_parameters: { message_id: origin, allow_sending_without_reply: true } }
    target[:message_thread_id] = thread_id if thread_id
    attempted = true
    response = TaskDeliveryErrors.with_connection_retry do
      Timeout.timeout(TIMEOUT) { api.sendMessage(**target) }
    end
    id = telegram_message_id(response)
    if id.is_a?(Integer) && id.positive?
      TelegramReplyReceipts.record_job_status(task.id, {
        chat_id: task.chat_id, message_id: id, message_thread_id: thread_id,
        reply_to_message_id: origin, role: 'bot', body: text
      }, version(task))
    end
    true
  rescue StandardError => e
    log_failure(task.id, e)
    return false unless claimed
    return true if attempted && !TaskDeliveryErrors.pre_send_connection_error?(e) &&
                   !TaskDeliveryErrors.definitive_telegram_rejection?(e)

    release_unsent(scope, task.id)
    false
  end

  def sync_pending(api)
    ids = ActiveRecord::Base.connection_pool.with_connection do
      BackgroundTask.where('telegram_status_message_id > 0')
                    .where("telegram_status_version != 'uneditable' AND telegram_status_version != #{VERSION_SQL}")
                    .order(:updated_at).limit(SYNC_BATCH).pluck(:id)
    end
    ids.each { |id| sync(id, api) }
  end

  def sync(task_id, api)
    EDIT_LOCK.synchronize do
      ActiveRecord::Base.connection_pool.with_connection do
        task = BackgroundTask.find_by(id: task_id, task_type: 'image_generate')
        return :unavailable unless task&.telegram_status_message_id&.positive?
        return :unavailable if task.telegram_status_version == 'uneditable'

        current = version(task)
        return :synced if task.telegram_status_version == current

        text = status_text(task)
        row = Message.find_by(chat_id: task.chat_id, message_id: task.telegram_status_message_id, role: 'bot')
        if row&.body != text
          outcome = edit(task, api, text)
          return outcome unless outcome == :synced
        end
        BackgroundTask.transaction do
          row&.update!(body: text, edited_at: Time.now)
          task.update_columns(telegram_status_version: current)
        end
        :synced
      end
    end
  rescue StandardError => e
    log_failure(task_id, e)
    :retry
  end

  def sync_failure_notice(notice, api)
    parent = BackgroundTask.find_by(id: notice.parent_task_id, chat_id: notice.chat_id,
                                    task_type: 'image_generate', status: 'failed')
    if parent&.telegram_status_message_id == -1 && TelegramReplyReceipts.job_status_pending?(parent.id)
      return :retry
    end
    return :unavailable unless parent&.telegram_status_message_id&.positive?

    sync(parent.id, api)
  end

  def edit(task, api, text)
    result = Timeout.timeout(TIMEOUT) do
      api.editMessageText(chat_id: task.chat_id, message_id: task.telegram_status_message_id, text: text)
    end
    result ? :synced : :retry
  rescue StandardError => e
    if TaskDeliveryErrors.definitive_telegram_rejection?(e)
      return :synced if e.message.match?(/message is not modified/i)

      task.update_columns(telegram_status_version: 'uneditable')
      return :unavailable
    end
    log_failure(task.id, e)
    :retry
  end

  def version(task)
    [task.status, task.lifecycle_phase, task.delivery_status].join('/')
  end

  def status_text(task)
    prefix = "Задача ##{task.id}"
    if task.status == 'failed'
      failure = task.params_hash['terminal_failure_transition'] || task.result_hash
      event = failure['event_type'] || ('image_persistence_failed' if task.delivery_status == 'delivered')
      return ImageFailureNotice.render(event_type: event, parent_task_id: task.id,
                                       stage: failure['failure_stage'], reason: failure['failure_reason'])
    end
    return "#{prefix} отменена до начала работы." if task.status == 'cancelled'
    return "#{prefix}: картинка доставлена." if task.delivery_status == 'delivered'
    return "#{prefix}: генерация завершена, доставка не подтверждена." if task.status == 'done'

    case task.lifecycle_phase
    when 'queued' then queue_confirmation(task.id)
    when 'retrying' then "#{prefix}: повторяю попытку."
    when 'delivering', 'persisting_delivery' then "#{prefix}: отправляю картинку."
    else "#{prefix}: готовлю картинку."
    end
  end

  def telegram_message_id(response)
    return response.message_id if response.respond_to?(:message_id)

    response.dig('result', 'message_id') || response['message_id'] if response.is_a?(Hash)
  end

  def release_unsent(scope, task_id)
    scope.where(telegram_status_message_id: -1).update_all(telegram_status_message_id: nil)
  rescue ActiveRecord::ActiveRecordError => e
    log_failure(task_id, e)
  end

  def log_failure(task_id, error)
    LOGGER.warn "Image job ##{task_id}: Telegram status update failed: #{error.class}"
  end
end
