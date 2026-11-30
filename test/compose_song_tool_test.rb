require_relative 'test_helper'
require 'ostruct'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

unless Settings.respond_to?(:auth)
  Settings.singleton_class.send(:define_method, :auth) {
    { 'rate_limits' => { 'suno' => { 'max' => 100, 'window_minutes' => 60 } } }
  }
end
unless Settings.respond_to?(:suno)
  Settings.singleton_class.send(:define_method, :suno) {
    { 'api_url' => 'https://api.sunoapi.org', 'api_key' => 'k', 'model' => 'V6_WILD', 'models' => %w[V6_WILD V6 V5_5] }
  }
end
unless Settings.respond_to?(:replies)
  Settings.singleton_class.send(:define_method, :replies) { {} }
end

require_relative '../lib/agent/tool_registry'
require_relative '../lib/agent/tool_result'
require_relative '../lib/rate_limiter'
require_relative '../lib/suno_client'
require_relative '../lib/agent/tools/suno'

# Tests for compose_song's `theme`-vs-`lyrics` split.
#
# Pre-split, compose_song's primary content arg was `lyrics` and the
# agent (running on the `agent` setting = DeepSeek) inline-composed lyrics
# every time. That bypassed the dedicated `lyrics` setting (Sonnet) — so
# the Sonnet upgrade was effectively dead code.
#
# Post-split: the agent fills `theme` (a short topic phrase) and leaves
# `lyrics` empty by default. SunoTaskHandler#compose_and_submit_generate
# sees nil/empty lyrics and routes through the Sonnet composer
# (`unless p['lyrics']` branch). The agent only fills `lyrics` when the
# user gave verbatim text or is editing a previously-generated song.
#
# These tests pin the params persisted to the BackgroundTask — the
# downstream handler path is exercised in suno_handler_chain_test.
class ComposeSongToolTest < BotTest
  CHAT = -1234567895

  def setup
    super
    @tool = Agent::ToolRegistry.find('compose_song')
    @user = OpenStruct.new(uid: 999, role: 'member')
  end

  def call_tool(args = {}, forum_thread_id: nil, context: {}, **keyword_args)
    args = keyword_args if args.empty? && !keyword_args.empty?
    ctx = { chat_id: CHAT, user: @user, forum_thread_id: forum_thread_id }.merge(context)
    @tool.handler.call(args, ctx)
  end

  def test_forum_thread_is_persisted
    call_tool({ 'theme' => 'thread song', 'title' => 'Thread' }, forum_thread_id: 41)
    assert_equal 41, last_song_params['forum_thread_id']
  end

  def last_song_params
    BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').last.params_hash
  end

  # --- theme → topic mapping (the route that triggers Sonnet composition) ---

  def test_theme_arg_persists_as_topic_in_task_params
    call_tool('theme' => 'про усталого программиста и его кота',
              'tags'  => 'indie folk', 'title' => 'Программист',
              'genre' => 'фолк')
    p = last_song_params
    assert_equal 'про усталого программиста и его кота', p['topic']
  end

  def test_empty_lyrics_arg_persists_as_nil_so_handler_routes_through_sonnet
    call_tool('theme' => 'про любовь', 'lyrics' => '',
              'tags' => 'pop', 'title' => 'Love', 'genre' => 'поп')
    p = last_song_params
    # Handler's guard is `unless p['lyrics']`. `""` is truthy in Ruby, so
    # an unnormalised empty-string would skip Sonnet entirely — the agent
    # tool must persist nil for the guard to fire.
    assert_nil p['lyrics'], 'empty `lyrics` arg must persist as nil to trigger Sonnet composition'
    assert_equal 'про любовь', p['topic']
  end

  def test_whitespace_only_lyrics_arg_persists_as_nil
    call_tool('theme' => 'про осень', 'lyrics' => "   \n\t  ",
              'tags' => 'jazz', 'title' => 'Autumn', 'genre' => 'джаз')
    assert_nil last_song_params['lyrics'],
               'whitespace-only `lyrics` must be normalised to nil — Sonnet should still compose'
  end

  def test_omitted_lyrics_arg_persists_as_nil
    call_tool('theme' => 'про море', 'tags' => 'surf rock', 'title' => 'Sea',
              'genre' => 'рок')
    assert_nil last_song_params['lyrics']
  end

  # --- verbatim lyrics path (user-supplied text) ---

  def test_explicit_lyrics_arg_passes_through_unchanged
    call_tool('theme'  => 'про шефа',
              'lyrics' => "[Verse 1]\nLine one\nLine two\n[Chorus]\nHey hey",
              'tags'   => 'pop', 'title' => 'Chief', 'genre' => 'поп')
    p = last_song_params
    assert_match(/\[Verse 1\]/, p['lyrics'].to_s)
    assert_match(/\[Chorus\]/,  p['lyrics'].to_s)
    # Theme is still persisted in topic — handler will prefer params['lyrics']
    # over Sonnet composition (the `unless p['lyrics']` short-circuit), but
    # we still keep topic for downstream telemetry / agent_event summaries.
    assert_equal 'про шефа', p['topic']
  end

  # --- negative_tags (structured Suno negativeTags channel) ---

  def test_negative_tags_arg_persists_in_task_params
    call_tool('theme' => 'про море', 'tags' => 'surf rock',
              'title' => 'Surf', 'genre' => 'рок',
              'negative_tags' => 'female vocals, acoustic guitar')
    assert_equal 'female vocals, acoustic guitar',
                 last_song_params['negative_tags']
  end

  def test_omitted_negative_tags_persists_as_empty_string
    call_tool('theme' => 'про лето', 'tags' => 'pop',
              'title' => 'Summer', 'genre' => 'поп')
    # Empty string (not nil) so SunoClient#submit's `unless empty?` guard
    # cleanly skips the negativeTags POST field.
    assert_equal '', last_song_params['negative_tags']
  end

  # --- schema/registration ---

  def test_tool_schema_advertises_theme_parameter
    schema = @tool.parameters
    assert schema.key?('theme'), '`theme` parameter must be registered'
    assert_match(/тема\/идея|theme/i, schema['theme'][:description].to_s,
                 'theme description must explain its purpose')
  end

  def test_lyrics_param_documents_leave_empty_by_default
    desc = @tool.parameters['lyrics'][:description].to_s
    assert_match(/оставляй пустым|по умолчанию|optional/i, desc,
                 'lyrics description must instruct agent to leave empty by default')
  end

  def test_lyrics_and_chorus_are_optional_in_both_provider_schemas
    %w[anthropic openai].each do |provider|
      definitions = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: provider)
      schema = if provider == 'anthropic'
        definitions.find { |item| item[:name] == 'compose_song' }[:input_schema]
      else
        definitions.find { |item| item.dig(:function, :name) == 'compose_song' }.dig(:function, :parameters)
      end
      %w[lyrics chorus instrumental music_requirements].each do |key|
        assert schema[:properties].key?(key)
        refute_includes schema[:required], key
      end
    end
  end

  def test_preserves_exact_chorus_original_brief_and_same_topic_context
    request = 'Напиши трек в ре дорийском. Припев: Подожди меня!'
    rows = [
      { id: 3, thread: 41, msg: 'source' },
      { id: 4, thread: 42, msg: 'other topic' },
      { id: 7, thread: 41, msg: 'after this request' }
    ]
    call_tool({ 'chorus' => 'Подожди меня!', 'music_requirements' => 'D Dorian; D E F G A B C' },
      forum_thread_id: 41, context: { request_text: request, message_id: 6, image_prompt_context: rows.to_json })
    params = last_song_params
    assert_nil params['lyrics']
    assert_equal 'Подожди меня!', params['chorus']
    assert_equal 'D Dorian; D E F G A B C', params['music_requirements']
    assert_equal request, params['request']
    assert_equal ['source'], JSON.parse(params['prompt_context']).map { |row| row['msg'] }
  end

  def test_revision_loads_the_replied_song_lyrics_in_the_same_topic
    source = BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done',
      external_id: 'prior-song', params: { lyrics: '[Verse] Original', forum_thread_id: 41 }.to_json)
    Message.create!(chat_id: CHAT, role: 'bot', body: 'audio', message_id: 10,
      bg_task_external_id: source.external_id, message_thread_id: 41)
    Message.create!(chat_id: CHAT, role: 'bot', body: '[Verse] Original', message_id: 11,
      reply_to_message_id: 10, message_thread_id: 41)

    call_tool({ 'revision_feedback' => 'Исправь рифму', 'lyrics' => 'Unrequested rewrite' },
      forum_thread_id: 41, context: { reply_to_message_id: 11 })
    assert_equal '[Verse] Original', last_song_params['prior_lyrics']
    assert_equal 'Исправь рифму', last_song_params['revision_feedback']
    assert_nil last_song_params['lyrics']

    result = call_tool({ 'revision_feedback' => 'Исправь рифму', 'revision_source_message_id' => 11 },
      forum_thread_id: 42)
    assert_equal 'failed', result.action_status
    assert_equal 2, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
  end
  def test_model_arg_persists_and_blank_means_default
    call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'V5_5' })
    assert_equal 'V5_5', last_song_params['model']
    call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => '  ' })
    assert_nil last_song_params['model'], 'blank model → nil → SunoClient default at submit'
  end

  # The model is optional (never forced on the agent) and its enum comes from
  # settings at definition time.
  def test_model_param_is_optional_with_enum_from_settings
    Settings.singleton_class.send(:alias_method, :__suno_schema, :suno) if Settings.respond_to?(:suno)
    Settings.singleton_class.send(:define_method, :suno) { { 'model' => 'V6_WILD', 'models' => %w[V6_WILD V6 V5_5] } }
    defn = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: 'anthropic')
                              .find { |d| d[:name] == 'compose_song' }
    refute_includes defn[:input_schema][:required], 'model'
    assert_equal %w[V6_WILD V6 V5_5], defn[:input_schema][:properties]['model'][:enum]
  ensure
    if Settings.singleton_class.method_defined?(:__suno_schema)
      Settings.singleton_class.send(:alias_method, :suno, :__suno_schema)
      Settings.singleton_class.send(:remove_method, :__suno_schema)
    else
      Settings.singleton_class.send(:remove_method, :suno) rescue nil
    end
  end
  def with_rate_limited_suno
    RateLimiter.singleton_class.send(:alias_method, :__exceeded_m, :exceeded?)
    RateLimiter.singleton_class.send(:define_method, :exceeded?) { |_, _, **_| true }
    RateLimiter.singleton_class.send(:alias_method, :__minutes_m, :minutes_until_free)
    RateLimiter.singleton_class.send(:define_method, :minutes_until_free) { |_, _, **_| 9 }
    RateLimiter.singleton_class.send(:alias_method, :__reply_m, :reply)
    RateLimiter.singleton_class.send(:define_method, :reply) { |_, _, **_| 'wait' }
    yield
  ensure
    RateLimiter.singleton_class.send(:alias_method, :exceeded?, :__exceeded_m) rescue nil
    RateLimiter.singleton_class.send(:remove_method, :__exceeded_m) rescue nil
    RateLimiter.singleton_class.send(:alias_method, :minutes_until_free, :__minutes_m) rescue nil
    RateLimiter.singleton_class.send(:remove_method, :__minutes_m) rescue nil
    RateLimiter.singleton_class.send(:alias_method, :reply, :__reply_m) rescue nil
    RateLimiter.singleton_class.send(:remove_method, :__reply_m) rescue nil
  end

  # Review #1: an unavailable model ("на v5" — V5 exists at Suno but isn't in
  # suno.models) must be refused in the tool, while the agent can still fix
  # it, instead of being silently swapped for the default at submit.
  def test_unavailable_model_is_refused_with_allowed_list_and_no_task
    result = call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'V5' })
    assert_kind_of String, result
    assert_match(/"V5" нет/, result)
    assert_match(/V6_WILD, V6, V5_5/, result)
    assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
  end

  def test_model_is_stored_as_the_exact_enum_value
    call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'v5_5' })
    assert_equal 'V5_5', last_song_params['model']
  end

  def test_enqueue_returns_task_bound_action_evidence
    result = call_tool({ 'theme' => 'про море', 'title' => 'Море' })
    task = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').last
    assert_instance_of Agent::ToolResult, result
    assert_equal 'compose_song', result.action
    assert_equal task.id, result.task_id
    assert_equal 'suno_generate', result.task_type
    assert_equal 'queued', result.action_status
    assert_equal 'queued', result.phase
    assert_equal 'pending', result.delivery
  end

  def test_rate_limit_does_not_create_a_lossy_scheduled_song
    with_rate_limited_suno do
      result = call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'V5_5', 'instrumental' => true })
      refute result.deferred?
      assert_equal 'failed', result.action_status
      assert_match(/Повтори полный запрос/, result.user_text)
      assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
    end
  end
end
