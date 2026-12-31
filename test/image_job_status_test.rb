require_relative 'test_helper'
require_relative '../lib/settings'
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

  def test_done_without_delivery_confirmation_is_not_success
    @job.mark_done!({}, delivery_status: 'unknown')
    with_receipts { ImageJobStatus.publish(@job.reload, @api) }
    assert_equal "Задача ##{@job.id}: доставка не подтверждена.", @requests.last.last[:text]
  end

  def test_shared_status_distinguishes_confirmed_failed_and_unknown_delivery
    status = TelegramJobStatus.prepare(-1001, 31, 8)
    @job.update!(telegram_job_status_id: status.id)
    @job.mark_done!({}, delivery_status: 'unknown')
    failed = status.jobs.create!(chat_id: -1001, task_type: 'suno_generate', params: '{}')
    failed.mark_done!({}, delivery_status: 'failed')
    sent = status.jobs.create!(chat_id: -1001, task_type: 'video_generate', params: '{}')
    sent.mark_done!({}, delivery_status: 'delivered')
    with_receipts { assert status.handoff(@api) }
    text = @requests.last.last[:text]
    assert_includes text, "Картинка ##{@job.id} · доставка не подтверждена"
    assert_includes text, "Песня ##{failed.id} · доставка не удалась"
    assert_includes text, "Видео ##{sent.id} · доставлено"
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

  def test_shared_status_recovers_the_original_preview_after_restart
    status = TelegramJobStatus.prepare(-1001, 31, 8)
    @job.update!(telegram_job_status_id: status.id, telegram_status_message_id: nil)
    @job.mark_done!({}, delivery_status: 'delivered')
    edits = []
    client = Object.new
    client.define_singleton_method(:edit_preview) { |**params| edits << params; true }
    client.define_singleton_method(:close) { }

    with_receipts do
      TelegramReplyReceipts.record_preview(-1001, 31, chat_id: -1001, message_id: 500,
        message_thread_id: 8, reply_to_message_id: 31, role: 'bot', body: 'Проверяю запрос')
      TelegramJobStatus.recover_open
      settings = Settings.instance_variable_get(:@_settings)
      Settings.instance_variable_set(:@_settings, OpenStruct.new(telegram: { 'token' => 'TEST' }))
      begin
        TelegramRichClient.stub(:new, client) { assert_equal :synced, TelegramJobStatus.sync(status.id, @api) }
      ensure
        Settings.instance_variable_set(:@_settings, settings)
      end
      TelegramReplyReceipts.flush_pending
    end

    assert_empty @requests
    assert_equal [500], edits.map { |edit| edit[:message_id] }
    assert_includes edits.first[:text], 'Проверяю запрос'
    assert_equal edits.first[:text], Message.find_by!(chat_id: -1001, message_id: 500).body
  end

  def test_moderation_is_visible_on_shared_status
    status = TelegramJobStatus.prepare(-1001, 31, nil)
    @job.update!(telegram_job_status_id: status.id, telegram_status_message_id: nil, status: 'failed',
                 result: { failure_reason: 'moderation' }.to_json)
    with_receipts { assert status.handoff(@api, activity: 'Думаю…', thread_id: 8) }
    assert_includes @requests.last.last[:text], 'фильтром содержимого'
  end

  def test_payment_failure_is_visible_on_shared_status
    status = TelegramJobStatus.prepare(-1001, 31, nil)
    @job.update!(telegram_job_status_id: status.id, telegram_status_message_id: nil, status: 'failed',
                 result: { failure_reason: 'payment_required' }.to_json)
    with_receipts { assert status.handoff(@api, activity: 'Думаю…', thread_id: 8) }
    assert_includes @requests.last.last[:text], 'требует оплаты'
  end

  def test_shared_status_without_a_published_preview_sends_only_one_message
    status = TelegramJobStatus.prepare(-1001, 31, nil)
    @job.update!(telegram_job_status_id: status.id, telegram_status_message_id: nil)
    with_receipts do
      assert status.handoff(@api, activity: 'Думаю…', thread_id: 8)
      @job.mark_done!({}, delivery_status: 'delivered')
      assert_equal :synced, TelegramJobStatus.sync(status.id, @api)
      TelegramJobStatus.sync_pending(@api)
    end

    assert_equal [:send, :edit], @requests.map(&:first)
    assert_equal 8, @requests.first.last[:message_thread_id]
    assert_equal 501, @requests.last.last[:message_id]
    assert_includes @requests.first.last[:text], 'Думаю…'
  end

  def test_failure_notice_waits_when_the_first_status_send_has_a_pending_receipt
    status = TelegramJobStatus.prepare(-1001, 31, 8)
    @job.update!(telegram_job_status_id: status.id, telegram_status_message_id: nil)
    @job.mark_failed!('failure', delivery_status: 'failed')
    notice = BackgroundTask.create!(chat_id: -1001, task_type: 'failure_notice', parent_task_id: @job.id,
                                    params: { text: 'Не удалось создать картинку' }.to_json)
    with_receipts do
      Message.stub(:transaction, ->(*) { raise ActiveRecord::StatementInvalid, 'database is locked' }) do
        assert status.handoff(@api)
      end
      assert_equal(-1, status.reload.message_id)
      assert_equal :pending, FailureNoticeHandler.new.call(notice, @api)
      TelegramReplyReceipts.flush_pending
      assert_equal :synced, status.sync(@api)
      assert_equal :done, FailureNoticeHandler.new.call(notice, @api)
    end
    assert_equal [:send], @requests.map(&:first)
  end

  def test_retrying_status_writes_leave_room_for_later_statuses
    failing = 5.times.map do |offset|
      chat = -2000 - offset
      status = TelegramJobStatus.prepare(chat, 31, nil)
      @job.class.create!(chat_id: chat, task_type: 'image_generate', telegram_job_status_id: status.id)
      status.update!(ready: true, message_id: 501)
      status.id
    end
    ready = TelegramJobStatus.prepare(-1001, 31, 8)
    @job.update!(telegram_job_status_id: ready.id, telegram_status_message_id: nil)
    ready.update!(ready: true)
    with_receipts do
      @api.stub(:editMessageText, ->(**) { raise Timeout::Error }) do
        TelegramJobStatus.sync_pending(@api)
        assert_empty @requests
        TelegramJobStatus.sync_pending(@api)
      end
    end
    assert_equal 5, TelegramJobStatus.where(id: failing).where.not(retry_at: nil).count
    assert_equal [:send], @requests.map(&:first)
  end

  def test_preexisting_image_jobs_keep_their_legacy_delivery
    older = BackgroundTask.create!(task_type: 'image_generate', chat_id: -1001,
                                   params: { origin_message_id: 12 }.to_json)
    refute ImageJobStatus.publish(older, @api)
    assert_empty @requests
  end
end
