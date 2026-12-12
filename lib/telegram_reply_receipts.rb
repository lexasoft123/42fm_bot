require 'fileutils'
require 'json'
require 'tempfile'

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
    origin.is_a?(Integer) && (File.file?(path(chat, origin)) || File.file?(preview_path(chat, origin)))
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
      return unless File.exist?(file)

      rows = JSON.parse(io.read)
      ActiveRecord::Base.connection_pool.with_connection do
        Message.transaction do
          rows.each do |attrs|
            status = attrs.delete('job_status')
            replace_body = attrs.delete('replace_body')
            message = Message.find_or_create_by!(attrs.slice('chat_id', 'message_id')) { |row| row.assign_attributes(attrs) }
            message.update!(body: attrs.fetch('body')) if replace_body && message.body != attrs.fetch('body')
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
end
