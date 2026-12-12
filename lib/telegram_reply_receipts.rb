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
    origin.is_a?(Integer) && File.file?(path(chat, origin))
  end

  def record(chat, origin, rows)
    file = path(chat, origin)
    directory = File.dirname(file)
    FileUtils.mkdir_p(directory, mode: 0o700)
    Tempfile.create('.pending-', directory) do |tmp|
      tmp.write(JSON.generate(rows))
      tmp.fsync
      File.rename(tmp.path, file)
    end
    flush(file)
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
            Message.find_or_create_by!(attrs.slice('chat_id', 'message_id')) { |row| row.assign_attributes(attrs) }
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
