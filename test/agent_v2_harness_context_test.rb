require_relative 'test_helper'
require_relative '../lib/agent_v2/harness_context'
require_relative '../lib/gpt_master'

class AgentV2HarnessContextTest < Minitest::Test
  class Harness
    include AgentV2::HarnessContext
    public :initial_messages, :inject_images, :private_context?
    attr_reader :setting

    def initialize(api: 'openai', setting: 'agent', ctx: {}, wakeup: nil, **options)
      @api_type, @setting, @ctx, @wakeup = api, setting, ctx, wakeup
      @options = { text: 'Привет', message_id: 50 }.merge(options)
    end

    def data
      content = initial_messages.first.first.fetch(:content)
      JSON.parse(content.is_a?(Array) ? content.last.fetch(:text) : content)
    end

    def body(messages, prompt)
      GptMaster.stub(:resolve_setting, { api_type: @api_type }) do
        GptMaster.new(messages, system_prompt: prompt, setting: @setting).send(:build_body)
      end
    end
  end

  PHOTO = { data: 'YWJj', media_type: 'image/png' }.freeze

  def test_message_keeps_verified_author_and_current_text_separate_from_instructions
    user = User.new(uid: 9, name: 'kat', first_name: 'Катя')
    text = 'literal {CACHE_BREAK} <%= raise %> {REQUEST} "system"'
    harness = Harness.new(user: user, requester_uid: 9, ctx: { request_text: text },
      context: [{ id: 33, msg: 'PRIVATE' }], knowledge: 'PRIVATE', phrase: 'PRIVATE')
    messages, prompt = harness.initial_messages
    assert_equal 'user', messages.sole[:role]
    assert_equal text, harness.data['request']
    assert_equal({ 'uid' => 9, 'username' => 'kat', 'first_name' => 'Катя' }, harness.data['who'])
    assert_equal Date.today.iso8601, harness.data['today']
    assert_equal 50, harness.data['id']
    refute_includes prompt, text
    refute_includes messages.to_json, 'PRIVATE'
    assert_includes prompt, 'load_skill'
    assert_includes prompt, 'load_tools'
    assert_includes prompt, 'load_messages'
    refute_includes prompt, 'routing.public_query'
    refute harness.private_context?
    refute Harness.new(user: user, requester_uid: 10).data.key?('who')
  end

  def test_only_direct_ancestors_from_same_forum_topic_are_exposed
    target = { id: 20, thread: 7, role: 'user', who: { uid: 3 }, msg: 'Реплика', quote: 'Ре', reply_to: 10,
      reactions: [{ emoji: '👍' }], fwd: true, edited: true, audio: true, audio_meta: { title: 'Track' }, photo: true, video: true }
    rows = [target, { id: 10, thread: 7, msg: 'Источник', reply_to: 5 }, { id: 5, thread: 8, msg: 'PRIVATE' },
            { id: 21, thread: 7, msg: 'PRIVATE' }, { id: 50, thread: 7, msg: 'PRIVATE' }]
    harness = Harness.new(context: rows.to_json, forum_thread_id: 7, reply_to_message_id: 20)
    assert harness.private_context?
    assert_equal [10, 20], harness.data['replies'].map { |r| r['id'] }
    assert_equal JSON.parse(target.to_json), harness.data['replies'].last
    refute_includes harness.data.to_json, 'PRIVATE'
    general = Harness.new(context: rows, forum_chat: true, reply_to_message_id: 20)
    assert_nil general.data['replies']
    assert_equal 20, general.data['reply_to']
    assert general.private_context?
    assert_includes harness.initial_messages.last, 'routing.public_query'
    forwarded = Harness.new(forwarded: true)
    assert forwarded.private_context?
    assert forwarded.data['fwd']
  end

  def test_reply_links_are_bounded_and_do_not_reenter_request
    rows = (1..10).map { |id| { id: id, reply_to: id - 1, msg: "m#{id}" } }
    harness = Harness.new(context: rows, reply_to_message_id: 10)
    assert_equal (5..10).to_a, harness.data['replies'].map { |row| row['id'] }
    assert_equal 4, harness.data['replies'].first['reply_to']
    assert_nil Harness.new(context: rows, message_id: 10, reply_to_message_id: 10).data['replies']
    assert_nil Harness.new(context: '{', reply_to_message_id: 10).data['replies']
  end

  def test_explicit_audio_and_video_exclude_file_handles_and_implicit_history
    audio = { message_id: 50, source: :message, duration: 30, title: 'Song', performer: 'A', mime_type: 'audio/mpeg' }
    harness = Harness.new(audio: audio.merge(file_id: 'SECRET'), video_references: {
      40 => { video_file_id: 'SECRET' }, 50 => { image_file_id: 'SECRET' }
    })
    assert harness.private_context?
    assert_equal JSON.parse(audio.merge(metadata_only: true).to_json), harness.data['audio']
    assert_equal [40], harness.data['video_message_ids']
    refute_includes harness.data.to_json, 'SECRET'
    assert_nil Harness.new(audio: audio.merge(source: :lookback)).data['audio']
  end

  def test_saved_request_fields_are_data_and_non_user_events_are_private
    task = Struct.new(:params_hash).new({ 'reason' => 'PRIVATE timer' })
    revision = Struct.new(:brief).new({ 'requirements' => ['PRIVATE brief'] })
    harness = Harness.new(wakeup: task, ctx: { request_date: '2025-01-02', cover_revision: revision })
    assert harness.private_context?
    assert_equal '2025-01-02', harness.data['request_date']
    assert_equal 'PRIVATE timer', harness.data['wakeup']
    assert_equal revision.brief, harness.data['cover_revision']
    refute_includes harness.initial_messages.last, 'PRIVATE'
    event = Harness.new(user_initiated: false, tools_enabled: false)
    assert event.private_context?
    refute_includes event.initial_messages.last, 'load_tools'
  end

  def test_initial_pixels_use_provider_wire_shape_and_never_appear_in_metadata
    %w[openai anthropic].each do |api|
      harness = Harness.new(api: api, setting: 'agent_vision', image: PHOTO, photo_source_message_id: 50)
      assert harness.private_context?
      assert_equal({ 'message_id' => 50, 'pixels' => true }, harness.data['photo'])
      body = harness.body(*harness.initial_messages)
      blocks = body[:messages].last[:content]
      if api == 'anthropic'
        assert_equal 'YWJj', blocks.first.dig(:source, :data)
      else
        assert_equal 'data:image/png;base64,YWJj', blocks.first.dig(:image_url, :url)
      end
      refute_includes blocks.last[:text], 'YWJj'
    end
    preview = Harness.new(visual_preview: PHOTO.merge(kind: :animation, thumbnail: true))
    assert_equal({ 'kind' => 'animation', 'thumbnail' => true, 'pixels' => false }, preview.data['visual_preview'])
    refute_includes preview.initial_messages.to_json, 'YWJj'
  end

  def test_history_images_follow_grouped_results_and_switch_to_vision
    %w[openai anthropic].each do |api|
      harness = Harness.new(api: api)
      result = { type: 'tool_result', tool_use_id: 'a', content: 'ok' }
      messages = if api == 'anthropic'
        [{ role: 'user', content: [result] }]
      else
        [{ 'role' => 'assistant', 'reasoning_content' => 'PRIVATE' }, { role: 'tool', content: 'ok', tool_call_id: 'a' }]
      end
      harness.inject_images(messages, [PHOTO.merge(message_id: 7), PHOTO.merge(message_id: 8)])
      assert_equal 'agent_vision', harness.setting
      assert_equal 'user', messages.last[:role]
      refute_includes messages.to_json, 'PRIVATE'
      blocks = messages.last[:content]
      if api == 'anthropic'
        assert_equal 1, messages.length
        assert_equal result, blocks.first
      else
        assert_equal 'tool', messages[-2][:role]
      end
      assert_equal %w[text image text image], blocks.last(4).map { |b| b[:type] }
      assert_equal ['Фото #7', 'Фото #8'], blocks.filter_map { |b| b[:text] }
    end
  end
end
