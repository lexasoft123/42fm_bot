require 'active_record'
require 'timeout'
require_relative '../lib/telegram_rich_client'
require_relative '../lib/task_handlers/task_delivery_errors'

# One status per user request. The live reply owns its message until the
# responder hands it off. Task workers only edit ready statuses.
class TelegramJobStatus < ActiveRecord::Base
  has_many :jobs, class_name: 'BackgroundTask'

  LOCKS = Array.new(32) { Mutex.new }.freeze
  TIMEOUT = 2
  LABELS = {
    'image_generate' => 'Картинка', 'video_generate' => 'Видео',
    'suno_generate' => 'Песня', 'suno_add_vocals' => 'Добавление вокала',
    'suno_cover_audio' => 'Кавер', 'suno_cover_art' => 'Обложка',
    'suno_wav_convert' => 'Конвертация в WAV', 'suno_separate_vocals' => 'Разделение аудио',
    'hindsight_memory' => 'Поиск по памяти', 'knowledge_review' => 'Ревизия знаний'
  }.freeze
  PHASES = { 'queued' => 'в очереди', 'retrying' => 'повторная попытка',
             'delivering' => 'отправляю результат', 'persisting_delivery' => 'сохраняю результат' }.freeze

  def self.for_request(chat_id, origin)
    find_by(chat_id: chat_id, origin_message_id: origin) if origin.to_i.positive?
  end

  def self.prepare(chat_id, origin, thread_id)
    find_or_create_by!(chat_id: chat_id, origin_message_id: origin) do |row|
      row.message_thread_id = thread_id
    end
  end

  def self.remember_preview(chat_id, origin, message_id, activity)
    return unless message_id.to_i.positive?

    scope = where(chat_id: chat_id, origin_message_id: origin, ready: false)
    scope.update_all(message_id: message_id, activity: activity, rich: true) if scope.exists?
  end

  def self.recover_open
    where(ready: false, id: BackgroundTask.where.not(telegram_job_status_id: nil).select(:telegram_job_status_id)).find_each do |status|
      preview = TelegramReplyReceipts.pending_preview(status.chat_id, status.origin_message_id)
      if preview && !status.message_id
        remember_preview(status.chat_id, status.origin_message_id, preview['message_id'], preview['body'])
      end
      status.update!(ready: true)
    end
  end

  def self.sync_pending(api)
    where(ready: true, closed: false).where('message_id IS NULL OR message_id > 0')
      .where('retry_at IS NULL OR retry_at <= ?', Time.now)
      .order(:updated_at).limit(5).pluck(:id).each { |id| sync(id, api) }
  end

  def self.sync(id, api)
    return :unavailable unless id && api

    LOCKS[id % LOCKS.length].synchronize do
      status = find_by(id: id)
      status ? status.sync(api) : :unavailable
    end
  rescue StandardError => e
    LOGGER.warn "Telegram job status ##{id} update failed: #{e.class}"
    :retry
  end

  def self.sync_task(task_id, api)
    task = BackgroundTask.find_by(id: task_id)
    return :unavailable unless task
    return sync(task.telegram_job_status_id, api) if task.telegram_job_status_id

    ImageJobStatus.sync(task_id, api)
  end

  def self.sync_failure_notice(notice, api)
    parent = BackgroundTask.find_by(id: notice.parent_task_id, chat_id: notice.chat_id, status: 'failed')
    return sync(parent.telegram_job_status_id, api) if parent&.telegram_job_status_id

    ImageJobStatus.sync_failure_notice(notice, api)
  end

  def handoff(api, live: nil, activity: nil, thread_id: nil)
    return false unless jobs.exists?

    if live&.message_id
      self.class.remember_preview(chat_id, origin_message_id, live.message_id, activity)
    elsif activity.present?
      self.class.where(id: id, ready: false).update_all(activity: activity)
    end
    if !ready?
      self.class.where(id: id, ready: false).update_all(ready: true, message_thread_id: thread_id || message_thread_id)
    end
    self.class.sync(id, api)
    true
  end

  def sync(api)
    return :retry unless ready?
    return :unavailable if uneditable?
    if message_id == -1
      return :retry if TelegramReplyReceipts.shared_status_pending?(id)

      # The receipt sweep can commit the ID before removing the journal.
      reload
      return :unavailable if message_id == -1
    end
    return :synced if closed?
    return :retry if retry_at && retry_at > Time.now

    tasks = jobs.select(:id, :task_type, :status, :delivery_status, :lifecycle_phase, :run_at, BackgroundTask::IMAGE_FAILURE_REASON).order(:id).to_a
    return :unavailable if tasks.empty?

    body = ([activity.presence || '📋 Задачи'] + tasks.map { |task| line(task) }).join("\n")
    terminal = tasks.none? { |task| task.status == 'pending' }
    return publish(api, body, terminal) unless message_id

    row = Message.find_by(chat_id: chat_id, message_id: message_id, role: 'bot')
    if row&.body != body
      client = TelegramRichClient.new(token: Settings.telegram['token']) if rich?
      result = if client
        client.edit_preview(chat_id: chat_id, message_id: message_id, text: body)
      else
        edit_plain(api, body)
      end
      return retry_later unless result
    end
    self.class.transaction do
      if row
        row.update!(body: body, edited_at: Time.now) if row.body != body
      else
        Message.create!(**receipt(message_id, body))
      end
      update!(closed: terminal && !jobs.pending.exists?, retry_at: nil, updated_at: Time.now)
    end
    :synced
  rescue TelegramRichClient::RateLimited => e
    retry_later([e.retry_after.to_i, 1].max)
  rescue StandardError => e
    permanent = TaskDeliveryErrors.definitive_telegram_rejection?(e) || e.is_a?(TelegramRichClient::Uneditable) ||
      (e.is_a?(TelegramRichClient::Rejected) && e.message.match?(/message to edit not found|message (?:can not|cannot|can't) be edited|bot was blocked|chat not found/i))
    if permanent
      update!(closed: true, uneditable: true)
      return :unavailable
    end

    retry_later
    raise
  ensure
    client&.close
  end

  private

  def retry_later(seconds = 15)
    update!(retry_at: Time.now + seconds)
    :retry
  end

  def edit_plain(api, body)
    Timeout.timeout(TIMEOUT) { api.editMessageText(chat_id: chat_id, message_id: message_id, text: body) }
  rescue StandardError => e
    raise unless TaskDeliveryErrors.definitive_telegram_rejection?(e) && e.message.match?(/message is not modified/i)

    true
  end

  def publish(api, body, terminal)
    return :unavailable unless api.respond_to?(:sendMessage)
    return :retry unless self.class.where(id: id, message_id: nil).update_all(message_id: -1).positive?

    target = { chat_id: chat_id, text: body,
               reply_parameters: { message_id: origin_message_id, allow_sending_without_reply: true } }
    target[:message_thread_id] = message_thread_id if message_thread_id
    response = Timeout.timeout(TIMEOUT) { api.sendMessage(**target) }
    accepted = TelegramReplyReceipts.message_id(response)
    return :unavailable unless accepted.to_i.positive?

    TelegramReplyReceipts.record_shared_status(id, receipt(accepted, body), terminal)
    :synced
  rescue StandardError => e
    if TaskDeliveryErrors.telegram_error_code(e) == 429 || TaskDeliveryErrors.pre_send_connection_error?(e)
      self.class.where(id: id, message_id: -1).update_all(message_id: nil)
    end
    raise
  end

  def receipt(id, body)
    { chat_id: chat_id, message_id: id, message_thread_id: message_thread_id,
      reply_to_message_id: origin_message_id, role: 'bot', body: body }
  end

  def line(task)
    label = LABELS.fetch(task.task_type, 'Задача')
    return "#{label} ##{task.id} · сервис генерации требует оплаты" if task.image_failure_reason == 'payment_required'
    return "#{label} ##{task.id} · запрос отклонён фильтром содержимого" if task.image_failure_reason == 'moderation'
    state = case task.status
    when 'failed' then task.delivery_status == 'delivered' ? 'доставлено, но не удалось сохранить' : 'ошибка'
    when 'cancelled' then 'отменено'
    when 'done'
      case task.delivery_status
      when 'delivered' then 'доставлено'
      when 'failed' then 'доставка не удалась'
      else 'доставка не подтверждена'
      end
    else
      if task.run_at
        "ждёт снятия лимита до #{task.run_at.getlocal.strftime('%H:%M')}"
      else
        PHASES.fetch(task.lifecycle_phase, 'в работе')
      end
    end
    "#{label} ##{task.id} · #{state}"
  end
end
