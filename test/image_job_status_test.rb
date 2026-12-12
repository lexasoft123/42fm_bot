require_relative 'test_helper'
require 'ostruct'
require 'telegram/bot'
require 'tmpdir'
require_relative '../lib/chat_context'
require_relative '../lib/task_runner'
require_relative '../lib/task_handlers/agent_event_handler'
require_relative '../lib/task_handlers/failure_notice_handler'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

class ImageJobStatusTest < BotTest
  def setup
    super
    @requests = []
    @api = Object.new
    requests = @requests
    @api.define_singleton_method(:sendMessage) do |**payload|
      requests << [:send, payload]
      OpenStruct.new(message_id: 501)
    end
    @api.define_singleton_method(:editMessageText) do |**payload|
      requests << [:edit, payload]
      OpenStruct.new(message_id: payload.fetch(:message_id))
    end
    @job = BackgroundTask.enqueue_agent_media!(
      { chat_id: -1001, user_initiated: true, message_id: 31 },
      task_type: 'image_generate', max_attempts: 60, params: { forum_thread_id: 8 }
    )
  end

  def with_receipts
    Dir.mktmpdir do |dir|
      TelegramReplyReceipts.stub(:directory, dir) { yield }
    end
  end

  def test_worker_updates_one_threaded_confirmation_from_queue_to_delivery
    with_receipts do
      test = self
      handler_class = Class.new do
        define_method(:call) do |task, api|
          test.assert_equal 'processing', task.lifecycle_phase
          task.mark_delivering!
          ImageJobStatus.sync(task.id, api)
          task.mark_done!({}, delivery_status: 'delivered')
          :done
        end
      end

      TaskRunner.stub(:handler_for, handler_class) do
        TaskRunner.new(@api).process_one(@job.id)
      end
      assert ImageJobStatus.publish(@job.reload, @api)
      ImageJobStatus.sync_pending(@api)
    end

    assert_equal [:send, :edit, :edit, :edit], @requests.map(&:first)
    assert_equal({ chat_id: -1001, text: "Задача ##{@job.id} поставлена в очередь.",
                   message_thread_id: 8, reply_parameters: { message_id: 31, allow_sending_without_reply: true } },
                 @requests.first.last)
    assert_equal [501] * 3, @requests.drop(1).map { |_, payload| payload[:message_id] }
    assert_equal ["Задача ##{@job.id}: готовлю картинку.", "Задача ##{@job.id}: отправляю картинку.",
                  "Задача ##{@job.id}: картинка доставлена."], @requests.drop(1).map { |_, p| p[:text] }
    assert_equal [[501, 31, "Задача ##{@job.id}: картинка доставлена."]],
                 Message.where(chat_id: -1001).pluck(:message_id, :reply_to_message_id, :body)
  end

  def test_acknowledged_confirmation_is_recovered_after_database_failure
    with_receipts do
      Message.stub(:transaction, ->(*) { raise ActiveRecord::StatementInvalid, 'database is locked' }) do
        assert ImageJobStatus.publish(@job, @api)
      end
      assert_equal(-1, @job.reload.telegram_status_message_id)
      assert ImageJobStatus.publish(@job, @api)
      TelegramReplyReceipts.flush_pending
      assert_equal 501, @job.reload.telegram_status_message_id
    end

    assert_equal [:send], @requests.map(&:first)
  end

  def test_terminal_failure_edits_the_status_instead_of_sending_a_notice
    with_receipts { assert ImageJobStatus.publish(@job, @api) }
    @job.mark_failed!('image_model_unavailable', delivery_status: 'failed')
    params = { event_type: 'image_failed', parent_task_id: @job.id, failure_reason: 'model_unavailable' }
    event = BackgroundTask.create!(task_type: 'agent_event', chat_id: @job.chat_id, parent_task_id: @job.id,
                                   params: params.to_json)
    notice = BackgroundTask.create!(task_type: 'failure_notice', chat_id: @job.chat_id, parent_task_id: @job.id,
                                    params: params.to_json)

    assert_equal :done, AgentEventHandler.new.call(event, @api)
    assert_equal :done, FailureNoticeHandler.new.call(notice, @api)
    assert_equal [:send, :edit], @requests.map(&:first)
    assert_equal 501, @requests.last.last[:message_id]
    assert_includes @requests.last.last[:text], 'Картинку не удалось сгенерировать'
  end

  def test_failed_edit_retries_after_task_has_already_finished
    with_receipts { assert ImageJobStatus.publish(@job, @api) }
    @job.mark_done!({}, delivery_status: 'delivered')
    @api.stub(:editMessageText, ->(**) { raise Timeout::Error }) do
      assert_equal :retry, ImageJobStatus.sync(@job.id, @api)
    end
    ImageJobStatus.sync_pending(@api)

    assert_equal [:send, :edit], @requests.map(&:first)
    assert_equal 'done/completed/delivered', @job.reload.telegram_status_version
  end

  def test_preexisting_image_jobs_keep_their_legacy_delivery
    older = BackgroundTask.create!(task_type: 'image_generate', chat_id: -1001,
                                   params: { origin_message_id: 12 }.to_json)
    refute ImageJobStatus.publish(older, @api)
    assert_empty @requests
  end
end
