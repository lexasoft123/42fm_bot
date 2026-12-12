require 'fileutils'
require_relative '../hindsight_reply'
require_relative 'failure_notice_handler'
require_relative '../hindsight_memory'

# Polls only a local atomic result file; inference never occupies a bot worker.
class HindsightMemoryHandler < FailureNoticeHandler
  def call(task, api)
    path = HindsightMemory.result_path(task)
    if HindsightMemory.enabled?(task.chat_id) && !task.params_hash['delivery_receipt'] &&
        !File.file?(path) && task.attempts + 1 < task.max_attempts
      return :pending
    end
    state = super
    FileUtils.rm_f(path) unless state == :pending
    state
  end

  private

  def delivery_format(text, _params)
    HindsightReply.telegram(text)
  end

  def reply_options(params)
    { reply_parameters: { message_id: params.fetch('origin'), allow_sending_without_reply: true } }
  end

  def delivery_text(task, _params)
    return HindsightMemory::OFFLINE unless HindsightMemory.enabled?(task.chat_id)
    raw = File.binread(HindsightMemory.result_path(task), 32769)
    return HindsightMemory::OFFLINE if raw.bytesize > 32768
    HindsightMemory.render(task, JSON.parse(raw))
  rescue Errno::ENOENT, JSON::ParserError, TypeError, ArgumentError
    HindsightMemory::OFFLINE
  end
end

TaskRunner.register('hindsight_memory', HindsightMemoryHandler)
