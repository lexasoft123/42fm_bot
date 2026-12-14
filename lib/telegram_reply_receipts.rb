require 'fileutils'
require 'json'
require 'tempfile'
require 'concurrent-ruby'
require_relative 'telegram_rich_client'
require_relative '../models/telegram_job_status'

# A replacement and its preview are two confirmed Telegram deliveries. Keep
# their receipts on the database volume until both history rows commit.
module TelegramReplyReceipts
  DIRECTORY = 'db/telegram-reply-receipts'.freeze
  module_function

  def directory = DIRECTORY

  def path(chat, origin)
    File.join(directory, "#{Integer(chat)}-#{Integer(origin)}.json")
  end

  def pending?(chat, origin)
    return false unless origin.is_a?(Integer)

    [path(chat, origin), preview_path(chat, origin), final_edit_path(chat, origin)].any? { |file| File.file?(file) }
  end

  def record(chat, origin, rows, replace_body: false)
    rows = rows.map { |attrs| attrs.merge(replace_body: true) } if replace_body
    write(path(chat, origin), rows)
  end

  def record_preview(chat, origin, attrs)
    write(preview_path(chat, origin), [attrs], flush: false)
  end

  def preview_path(chat, origin)
    File.join(directory, "#{Integer(chat)}-#{Integer(origin)}-preview.json")
  end

  def final_edit_path(chat, origin)
    File.join(directory, "#{Integer(chat)}-#{Integer(origin)}-final-edit.json")
  end

  def defer_final_edit(chat, origin, attrs, retry_after:)
    schedule_final_edit(final_edit_path(chat, origin), attrs.merge(replace_body: true), retry_after)
  end

  # The scheduled task leaves delivery workers free during the cooldown.
  # After a restart, the recurring receipt sweep picks up the saved edit.
  def schedule_final_edit(file, attrs, retry_after)
    delay = [retry_after.to_i, 1].max + 0.05
    write(file, [attrs.merge('final_edit_after' => Time.now.to_f + delay)], flush: false)
    Concurrent::ScheduledTask.execute(delay) { flush(file) }
  end

  def discard_preview(chat, origin, message_id)
    path = preview_path(chat, origin)
    begin
      File.open(path) do |io|
        io.flock(File::LOCK_EX)
        File.unlink(path) if File.exist?(path)
      end
    rescue Errno::ENOENT
      # The pending receipt may already have been written to history.
    end
    ActiveRecord::Base.connection_pool.with_connection do
      Message.where(chat_id: chat, message_id: message_id, reply_to_message_id: origin, role: 'bot').delete_all
    end
  end

  def record_job_status(task_id, attrs, version)
    write(job_status_path(task_id), [attrs.merge(job_status: { task_id: task_id, version: version })])
  end

  def pending_preview(chat, origin)
    JSON.parse(File.read(preview_path(chat, origin))).first
  rescue Errno::ENOENT, JSON::ParserError
    nil
  end

  def message_id(response)
    return response.message_id if response.respond_to?(:message_id)

    response.dig('result', 'message_id') || response['message_id'] if response.is_a?(Hash)
  end

  def record_shared_status(id, attrs, closed)
    write(shared_status_path(id), [attrs.merge(shared_status: { id: id, closed: closed })])
  end

  def shared_status_pending?(id)
    File.file?(shared_status_path(id))
  end

  def shared_status_path(id)
    File.join(directory, "shared-job-#{Integer(id)}.json")
  end

  def job_status_pending?(task_id)
    File.file?(job_status_path(task_id))
  end

  def job_status_path(task_id)
    File.join(directory, "job-#{Integer(task_id)}.json")
  end

  def write(file, rows, flush: true)
    directory = File.dirname(file)
    FileUtils.mkdir_p(directory, mode: 0o700)
    Tempfile.create('.pending-', directory) do |tmp|
      tmp.write(JSON.generate(rows))
      tmp.fsync
      File.rename(tmp.path, file)
    end
    flush(file) if flush
  end

  def flush_pending
    Dir.glob(File.join(directory, '*.json')).each { |file| flush(file) }
  end

  def flush(file)
    File.open(file) do |io|
      return unless io.flock(File::LOCK_EX | File::LOCK_NB)
      return unless File.stat(file).ino == io.stat.ino

      rows = JSON.parse(io.read)
      if rows.first&.key?('final_edit_after')
        return unless deliver_deferred_edit(file, rows.first)

        # Acknowledge the Telegram edit durably before attempting the DB write.
        rows.first.delete('final_edit_after')
        write(file, rows, flush: false)
      end
      ActiveRecord::Base.connection_pool.with_connection do
        Message.transaction do
          rows.each do |attrs|
            status = attrs.delete('job_status')
            shared = attrs.delete('shared_status')
            replace_body = attrs.delete('replace_body')
            message = Message.find_or_create_by!(attrs.slice('chat_id', 'message_id')) { |row| row.assign_attributes(attrs) }
            message.update!(body: attrs.fetch('body')) if replace_body && message.body != attrs.fetch('body')
            if shared
              status_id = shared.fetch('id')
              closed = shared.fetch('closed') && !BackgroundTask.pending.where(telegram_job_status_id: status_id).exists?
              TelegramJobStatus.where(id: status_id, chat_id: attrs.fetch('chat_id'), message_id: -1)
                               .update_all(message_id: attrs.fetch('message_id'), closed: closed)
            end
            if status
              BackgroundTask.where(id: status.fetch('task_id'), chat_id: attrs.fetch('chat_id'),
                                   task_type: 'image_generate', telegram_status_message_id: -1)
                            .update_all(telegram_status_message_id: attrs.fetch('message_id'),
                                        telegram_status_version: status.fetch('version'))
            end
          end
        end
      end
      File.unlink(file)
    end
  rescue Errno::ENOENT
    # Another worker finished this file first.
  rescue ActiveRecord::ActiveRecordError => e
    LOGGER.warn "Telegram reply accepted, history persistence pending: #{e.class}" if defined?(LOGGER)
  end

  def deliver_deferred_edit(file, attrs)
    return false if Time.now.to_f < attrs.fetch('final_edit_after')

    client = TelegramRichClient.new(token: Settings.telegram['token'])
    target = { chat_id: attrs.fetch('chat_id'), message_id: attrs.fetch('message_id'),
               reply_markup: { inline_keyboard: [] } }
    begin
      client.edit_rich(**target, markdown: attrs.fetch('body'))
    rescue TelegramRichClient::FormattingRejected
      client.edit_literal(**target, text: attrs.fetch('body'))
    end
    true
  rescue TelegramRichClient::RateLimited => e
    schedule_final_edit(file, attrs, e.retry_after)
    false
  rescue TelegramRichClient::Uneditable, TelegramRichClient::FormattingRejected => e
    LOGGER.warn "[chat=#{attrs['chat_id']}] Telegram deferred final edit rejected: #{e.class}" if defined?(LOGGER)
    File.unlink(file)
    false
  rescue TelegramRichClient::Error => e
    LOGGER.warn "[chat=#{attrs['chat_id']}] Telegram deferred final edit pending: #{e.class}" if defined?(LOGGER)
    false
  ensure
    client&.close
  end
end
