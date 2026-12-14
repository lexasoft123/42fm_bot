require_relative 'test_helper'
require 'minitest/mock'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

require_relative '../lib/chat_context'
require_relative '../lib/telegram_file'
require_relative '../lib/image_gen'
require_relative '../lib/task_runner'
require_relative '../lib/task_handlers/agent_event_emitter'
require_relative '../lib/task_handlers/failure_notice_handler'
require_relative '../lib/task_handlers/image_gen_handler'

# ImageGenTaskHandler poll-error handling: a persistently-erroring status
# endpoint (Atlas 500) must fail the task fast (+ queue an agent notice) after a few CONSECUTIVE
# errors instead of masking it as :pending until the 60-attempt timeout, while a
# single transient blip is tolerated.
class ImageGenPollErrorTest < BotTest
  CHAT = -1002000

  class FakeApi
    attr_reader :sent
    def initialize; @sent = []; end
    def sendMessage(**kw); @sent << kw; { 'ok' => true, 'result' => { 'message_id' => 1 } }; end
  end

  class FakeAdapter
    def initialize(result); @result = result; end
    def name; 'atlas'; end
    def poll_once(_id); @result; end
  end

  def setup
    super
    @handler = ImageGenTaskHandler.new
    @api = FakeApi.new
  end

  def make_task(poll_errors: nil)
    p = { 'provider' => 'atlas', 'request' => 'нарисуй кота' }
    p['poll_errors'] = poll_errors if poll_errors
    BackgroundTask.create!(task_type: 'image_generate', chat_id: CHAT, max_attempts: 60,
                           external_id: 'pred-x', params: p.to_json)
  end

  # Swap ImageGen.adapter_for for one returning our fake adapter.
  def with_adapter(result)
    sc = ImageGen.singleton_class
    sc.send(:alias_method, :__adapter_for, :adapter_for)
    ImageGen.define_singleton_method(:adapter_for) { |_p| FakeAdapter.new(result) }
    yield
  ensure
    sc.send(:alias_method, :adapter_for, :__adapter_for)
    sc.send(:remove_method, :__adapter_for)
  end

  def test_poll_error_increments_and_stays_pending_under_threshold
    task = make_task
    out = with_adapter(:poll_error) { @handler.call(task, @api) }
    assert_equal :pending, out
    # Fresh load (params_hash memoizes; reload doesn't clear the ivar) so this
    # asserts the DB persistence, not just the in-memory mutation.
    assert_equal 1, BackgroundTask.find(task.id).params_hash['poll_errors']
    assert_empty @api.sent, 'no failure notice below threshold'
  end

  def test_poll_error_fails_and_queues_agent_notice_at_threshold
    # Already at (MAX-1) consecutive errors; this one trips the threshold.
    task = make_task(poll_errors: ImageGenTaskHandler::MAX_POLL_ERRORS - 1)
    out = with_adapter(:poll_error) { @handler.call(task, @api) }
    assert_equal :failed, out
    assert_equal 'failed', task.reload.status
    assert_empty @api.sent, 'agent event owns the user-facing failure reply'
    event = BackgroundTask.where(task_type: 'agent_event').last
    refute_nil event
    assert_equal 'image_failed', event.params_hash['event_type']
    assert_equal task.id, event.params_hash['parent_task_id']
    assert_includes event.params_hash['summary'], "Задача ##{task.id}"
  end

  def test_healthy_poll_resets_error_streak
    task = make_task(poll_errors: 3)
    out = with_adapter(:pending) { @handler.call(task, @api) } # a real 200 "processing" poll
    assert_equal :pending, out
    assert_equal 0, BackgroundTask.find(task.id).params_hash['poll_errors'], 'streak reset on healthy poll'
  end

  def test_verified_brief_reaches_the_provider_unchanged
    brief = "A radio tower against a blue background.\nCaption: The station resumed broadcasting on Monday."
    task = BackgroundTask.create!(task_type: 'image_generate', chat_id: CHAT, max_attempts: 60,
      params: { request: 'Draw a scene based on the station update', verified_brief: brief,
                verified_sources: [{ source: 'https://radio.example/update', quote: 'Broadcasting resumed on Monday.' }],
                prompt_context: '', prompt_knowledge: '' }.to_json)
    submissions = []
    adapter = FakeAdapter.new(:pending)
    adapter.define_singleton_method(:synchronous?) { false }
    adapter.define_singleton_method(:submit) do |**payload|
      submissions << payload
      'verified-image-job'
    end
    ImageGen::Catalog.stub(:default_key, nil) do
      ImageGen.stub(:current_adapter, adapter) do
        ImageGen.stub(:adapter_for, adapter) do
          @handler.stub(:compose_image_prompt, ->(*) { flunk 'the verified brief needs no further composition' }) do
            assert_equal :pending, @handler.call(task, @api)
            assert_equal :pending, @handler.call(BackgroundTask.find(task.id), @api)
          end
        end
      end
    end

    assert_equal [brief], submissions.map { |payload| payload.fetch(:prompt) }
    assert_equal 'verified-image-job', task.reload.external_id
  end

  def test_removed_verified_fact_stops_image_submission_and_queues_one_plain_notice
    fact = Knowledge.create!(chat_id: CHAT, topic: 'Radio host', content: 'Repairs tapes', deleted_at: Time.now)
    refs = [[fact.id, Digest::SHA256.hexdigest("#{fact.topic}\0#{fact.content}")]]
    task = BackgroundTask.create!(task_type: 'image_generate', chat_id: CHAT, max_attempts: 60,
      params: { request: 'Draw the host', verified_brief: 'Host at a radio studio',
                verified_fact_refs: refs, forum_thread_id: 35 }.to_json)
    adapter = FakeAdapter.new(:pending)
    submissions = []
    adapter.define_singleton_method(:submit) { |**payload| submissions << payload; 'job-id' }

    ImageGen::Catalog.stub(:default_key, nil) do
      ImageGen.stub(:current_adapter, adapter) do
        assert_equal :failed, @handler.call(task, @api)
      end
    end

    failed = BackgroundTask.find(task.id)
    assert_empty submissions
    assert_nil failed.external_id
    assert_equal 'memory_sources_changed', failed.result_hash.fetch('error')
    notices = BackgroundTask.where(parent_task_id: task.id).to_a
    assert_equal ['failure_notice'], notices.map(&:task_type)
    notice = notices.first
    assert_equal 35, notice.params_hash.fetch('forum_thread_id')
    assert_equal notice.id, Agent::ErrorReporter.report_task_failure(failed).id
    assert_equal :done, FailureNoticeHandler.new.call(notice, @api)
    assert_equal 1, @api.sent.size
    text = @api.sent.first.fetch(:text)
    assert_equal ImageJobStatus.status_text(failed), text
    assert_includes text, 'Генерация изображения не запущена'
    assert_includes text, 'факты из памяти чата изменились'
  end
end
