require_relative 'test_helper'
require 'minitest/mock'
require 'ostruct'
require_relative '../lib/agent/tool_registry'
require_relative '../lib/rate_limiter'
require_relative '../lib/agent/tools/video_gen'

unless Settings.respond_to?(:auth)
  def Settings.auth = { 'rate_limits' => {} }
end

class GenerateVideoToolTest < BotTest
  CHAT = -20
  TOPIC = 7
  ORIGIN = 95

  def setup
    super
    @tool = Agent::ToolRegistry.find('generate_video')
    @ctx = { chat_id: CHAT, forum_chat: true, forum_thread_id: TOPIC,
             message_id: ORIGIN, user: OpenStruct.new(uid: 9, role: 'member'), user_initiated: true }
  end

  def invoke(mode: 'text', ids: nil, **context)
    args = { 'mode' => mode, 'prompt' => 'Облака пролетают над башней.' }
    args['source_message_ids'] = ids unless ids.nil?
    VideoGen.stub(:enabled?, true) { @tool.handler.call(args, @ctx.merge(context)) }
  end

  def test_text_without_references_reuses_task_on_redelivery
    live = { ORIGIN => { image_file_id: 'unrelated-photo' } }
    first = invoke(video_references: live)
    replay = invoke(video_references: {})
    assert_equal 'queued', first.action_status
    assert_equal 'generate_video', first.action
    assert_equal first.task_id, replay.task_id

    task = BackgroundTask.find(first.task_id)
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'video_generate').count
    assert_equal ORIGIN.to_s, task.video_request_key
    assert_equal 'text', task.params_hash.fetch('mode')
    assert_equal 'wan-3.0', task.params_hash.fetch('model')
    assert_equal 'Облака пролетают над башней.', task.params_hash.fetch('prompt')
    assert_empty task.params_hash.fetch('image_file_ids')
    assert_empty task.params_hash.fetch('video_file_ids')
  end

  def test_mixed_references_resolve_and_keep_model_order
    Message.create!(chat_id: CHAT, message_thread_id: TOPIC, message_id: 24, role: 'user',
                    attachment_video_file_id: 'stored-clip', attachment_video_file_size: 1_024)
    Message.create!(chat_id: CHAT, message_thread_id: TOPIC, message_id: 25, role: 'user',
                    attachment_photo_file_id: 'stored-photo')
    result = invoke(mode: 'reference', ids: [ORIGIN, 24, 25], video_references: { ORIGIN => { image_file_id: 'live-photo' } })

    assert_equal 'queued', result.action_status
    params = BackgroundTask.find(result.task_id).params_hash
    assert_equal 'reference', params.fetch('mode')
    assert_equal %w[live-photo stored-photo], params.fetch('image_file_ids')
    assert_equal ['stored-clip'], params.fetch('video_file_ids')
    assert_equal TOPIC, params.fetch('forum_thread_id')
    assert_equal ORIGIN, params.fetch('origin_message_id')
  end

  def test_a_replied_photo_can_be_the_exact_first_frame
    result = invoke(mode: 'image', ids: [55], video_references: { 55 => { image_file_id: 'reply-photo' } })
    params = BackgroundTask.find(result.task_id).params_hash
    assert_equal 'image', params.fetch('mode')
    assert_equal ['reply-photo'], params.fetch('image_file_ids')
    assert_empty params.fetch('video_file_ids')
  end

  def test_unavailable_cross_topic_and_cross_chat_sources_do_not_create_task
    Message.create!(chat_id: CHAT, message_thread_id: TOPIC + 1, message_id: 26, role: 'user',
                    attachment_photo_file_id: 'other-topic')
    Message.create!(chat_id: CHAT - 1, message_thread_id: TOPIC, message_id: 27, role: 'user',
                    attachment_video_file_id: 'other-chat')
    Message.create!(chat_id: CHAT, message_thread_id: TOPIC, message_id: 28, role: 'user',
                    attachment_photo_file_id: 'valid-photo')
    assert_equal 'failed', invoke(mode: 'reference', ids: [28, 26]).action_status
    assert_equal 'failed', invoke(mode: 'reference', ids: [27]).action_status
    assert_equal 'failed', invoke(mode: 'reference', ids: []).action_status
    assert_empty BackgroundTask.where(task_type: 'video_generate')
  end

  def test_oversized_video_or_wrong_mode_does_not_create_task
    refs = { 25 => { video_file_id: 'small-clip' },
             26 => { video_file_id: 'huge-clip', video_file_size: VideoGen::MAX_VIDEO_BYTES + 1 } }
    assert_equal 'failed', invoke(mode: 'image', ids: [25], video_references: refs).action_status
    assert_equal 'failed', invoke(mode: 'reference', ids: [26], video_references: refs).action_status
    assert_equal 'failed', invoke(mode: 'text', ids: [25], video_references: refs).action_status
    assert_empty BackgroundTask.where(task_type: 'video_generate')
  end

  def test_user_turn_and_chat_rate_limit_are_enforced
    assert_equal 'failed', invoke(user_initiated: false).action_status
    assert_equal 'queued', invoke.action_status
    assert_equal 'failed', invoke(message_id: ORIGIN + 1, forum_thread_id: TOPIC + 1).action_status
    assert_equal 1, BackgroundTask.where(task_type: 'video_generate').count
  end

  def test_separate_deliverables_have_durable_keys_and_share_the_rate_limit
    Chat.create!(chat_id: CHAT, rate_limits: { 'video' => { 'max' => 2, 'window_minutes' => 10 } }.to_json)
    first = invoke(video_output: [94, 0, 5])
    second = invoke(video_output: [94, 8, 14])
    assert_equal 'queued', first.action_status
    assert_equal 'queued', second.action_status
    refute_equal first.task_id, second.task_id
    assert_equal first.task_id, invoke(video_output: [94, 0, 5]).task_id
    assert_equal 'failed', invoke(video_output: [94, 17, 22]).action_status
    assert_equal 'failed', invoke.action_status
    assert_equal %W[#{ORIGIN}:94:0:5 #{ORIGIN}:94:8:14], BackgroundTask.order(:id).pluck(:video_request_key)
  end

  def test_existing_single_delivery_does_not_get_duplicated_as_a_variant
    Chat.create!(chat_id: CHAT, rate_limits: { 'video' => { 'max' => 3, 'window_minutes' => 10 } }.to_json)
    original = invoke
    assert_equal 'queued', original.action_status
    assert_equal 'failed', invoke(video_output: [94, 0, 5]).action_status
    assert_equal original.task_id, BackgroundTask.where(task_type: 'video_generate').sole.id
  end
end
