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
    { 'api_url' => 'https://api.sunoapi.org', 'api_key' => 'k', 'model' => 'V6_1_WILD', 'models' => %w[V6_1_WILD V6_1 V6_WILD V6 V5_5] }
  }
end
unless Settings.respond_to?(:replies)
  Settings.singleton_class.send(:define_method, :replies) { {} }
end

require_relative '../lib/agent/tool_registry'
require_relative '../lib/agent/tool_result'
require_relative '../lib/rate_limiter'
require_relative '../lib/telegram_file'
require_relative '../lib/agent/tools/cover_art'   # provides SONG_TASK_TYPES
require_relative '../lib/agent/tools/cover_audio'
require_relative '../lib/agent/tools/add_vocals'

# Tests for the cover_audio tool's source-lyrics resolution chain — the
# handler-side fallback that copies lyrics from a previously-generated
# bot Suno song when the user replies to it asking for a cover. Mirrors
# cover_art_tool_test's reply-target resolution pattern.
#
# Why this exists: the tool description tells the agent to copy original
# lyrics into `lyrics` when remaking a prior bot song, but the agent only
# sees lyrics that are still in the 50-msg chat-context window. For songs
# scrolled past that window, the agent leaves `lyrics` empty and the
# handler resolves via reply target → bg_task_external_id → source task.
class CoverAudioToolTest < BotTest
  CHAT = -1234567894

  def setup
    super
    @tool = Agent::ToolRegistry.find('cover_audio')
    @user = OpenStruct.new(uid: 999, role: 'member')
  end

  def make_song(task_type:, external_id:, title:, lyrics: nil, result: nil)
    params = { title: title, user_uid: 1 }
    params[:lyrics] = lyrics if lyrics
    BackgroundTask.create!(
      task_type: task_type, chat_id: CHAT, max_attempts: 60,
      status: 'done', external_id: external_id,
      params: params.to_json,
      result: result&.to_json
    )
  end

  def make_bot_audio_msg(message_id:, body:, bg_task_external_id: nil)
    Message.create!(role: 'bot', chat_id: CHAT, message_id: message_id, body: body,
                    bg_task_external_id: bg_task_external_id)
  end

  def call_tool(args, reply_to_message_id: nil, forum_thread_id: nil)
    args = { 'upload_url' => 'https://example.com/source.mp3' }.merge(args)
    ctx = { chat_id: CHAT, user: @user, reply_to_message_id: reply_to_message_id,
            forum_thread_id: forum_thread_id }
    @tool.handler.call(args, ctx)
  end

  def test_requested_voice_on_upload_tools_and_retries
    %w[add_vocals cover_audio].each do |name|
      tool = Agent::ToolRegistry.find(name)
      assert tool.parameters['vocal_gender'][:optional]
      ctx = { chat_id: CHAT, user: @user, request_text: 'Сделай с женским хриплым вокалом' }
      args = { 'upload_url' => 'https://example.com/song.mp3', 'style' => 'blues' }
      task = BackgroundTask.find(tool.handler.call(args, ctx).task_id)
      assert_equal 'f', task.params_hash['vocal_gender']
      task.update!(status: 'failed')
      retry_args = { 'retry_of_task_id' => task.id }
      retry_task = BackgroundTask.find(tool.handler.call(retry_args, ctx.merge(request_text: 'Повтори')).task_id)
      assert_equal 'f', retry_task.params_hash['vocal_gender']
      retry_task.update!(status: 'failed')
      changed = tool.handler.call(retry_args, ctx.merge(request_text: 'Try again with a male singer'))
      assert_equal 'm', BackgroundTask.find(changed.task_id).params_hash['vocal_gender']
    end
  end

  def test_cover_and_add_vocals_persist_forum_thread
    call_tool({ 'style' => 'jazz', 'title' => 'Cover' }, forum_thread_id: 44)
    assert_equal 44, BackgroundTask.where(task_type: 'suno_cover_audio').last.params_hash['forum_thread_id']
    tool = Agent::ToolRegistry.find('add_vocals')
    tool.handler.call({ 'upload_url' => 'https://example.com/source.mp3', 'title' => 'Vocals' },
                      { chat_id: CHAT, user: @user, forum_thread_id: 45 })
    assert_equal 45, BackgroundTask.where(task_type: 'suno_add_vocals').last.params_hash['forum_thread_id']
  end

  # compose_song path: the source task carries locally-composed lyrics in
  # params['lyrics']. Reply target → bg_task_external_id → those lyrics.
  def test_reply_to_compose_song_copies_params_lyrics_when_args_lyrics_empty
    make_song(task_type: 'suno_generate', external_id: 'src-task-1',
              title: 'Звёзды', lyrics: "[Verse 1]\nЗвёзды зажигают,\n[Chorus]\nДля кого-то нужно")
    msg_id = 71001
    make_bot_audio_msg(message_id: msg_id, body: '[песня: Звёзды]',
                       bg_task_external_id: 'src-task-1')

    call_tool({ 'style' => 'jazz', 'title' => 'Звёзды (jazz)' },
              reply_to_message_id: msg_id)

    cover = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last
    assert_match(/\[Verse 1\]/, cover.params_hash['lyrics'])
    assert_match(/Для кого-то нужно/, cover.params_hash['lyrics'])
  end

  def test_cover_and_add_vocals_enqueues_return_task_bound_action_evidence
    cover = call_tool({ 'style' => 'jazz', 'title' => 'Cover' })
    cover_task = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last
    assert_equal ['cover_audio', cover_task.id, 'suno_cover_audio', 'queued', 'pending'],
                 [cover.action, cover.task_id, cover.task_type, cover.phase, cover.delivery]

    vocals_tool = Agent::ToolRegistry.find('add_vocals')
    vocals = vocals_tool.handler.call(
      { 'upload_url' => 'https://example.com/source.mp3', 'style' => 'soul', 'title' => 'Vocals' },
      { chat_id: CHAT, user: @user }
    )
    vocals_task = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_add_vocals').last
    assert_equal ['add_vocals', vocals_task.id, 'suno_add_vocals', 'queued', 'pending'],
                 [vocals.action, vocals.task_id, vocals.task_type, vocals.phase, vocals.delivery]
  end

  # add_vocals / cover_audio path: source's params['lyrics'] is nil — lyrics
  # come from Suno's response and live in result clips' :lyrics field.
  def test_reply_to_add_vocals_copies_clip_lyrics_when_params_lyrics_empty
    make_song(task_type: 'suno_add_vocals', external_id: 'src-task-2',
              title: 'Подпевка',
              result: [{ 'lyrics' => "[Chorus]\nSuno-echoed lyrics", 'audio_url' => 'x' },
                       { 'lyrics' => 'second clip',                  'audio_url' => 'y' }])
    msg_id = 71002
    make_bot_audio_msg(message_id: msg_id, body: '[песня: Подпевка]',
                       bg_task_external_id: 'src-task-2')

    call_tool({ 'style' => 'metal', 'title' => 'Подпевка (metal)' },
              reply_to_message_id: msg_id)

    cover = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last
    assert_equal "[Chorus]\nSuno-echoed lyrics", cover.params_hash['lyrics']
  end

  def test_reply_to_cover_does_not_reuse_truncated_topic_echo_as_lyrics
    topic = 'Make the vocal melody fit the brass progression. ' * 20
    source = make_song(task_type: 'suno_cover_audio', external_id: 'cover-echo', title: 'Cover',
                       result: [{ 'lyrics' => topic.slice(0, SunoClient::COVER_TOPIC_LIMIT) }])
    source.update!(params: source.params_hash.merge('topic' => topic).to_json)
    make_bot_audio_msg(message_id: 71009, body: '[песня: Cover]', bg_task_external_id: 'cover-echo')

    call_tool({ 'style' => 'jazz', 'title' => 'New cover' }, reply_to_message_id: 71009)

    assert_equal '', BackgroundTask.where(task_type: 'suno_cover_audio').last.params_hash['lyrics']
  end

  # Explicit `lyrics` from the agent must always win over the auto-resolved
  # source — covers the "user wants to change a verse" use case.
  def test_explicit_lyrics_arg_wins_over_source_resolution
    make_song(task_type: 'suno_generate', external_id: 'src-task-3',
              title: 'Original', lyrics: 'original verses')
    msg_id = 71003
    make_bot_audio_msg(message_id: msg_id, body: '[песня: Original]',
                       bg_task_external_id: 'src-task-3')

    call_tool({ 'style' => 'punk', 'title' => 'Original (edit)',
                'lyrics' => "[Verse 1]\nedited verbatim text" },
              reply_to_message_id: msg_id)

    cover = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last
    assert_match(/edited verbatim/, cover.params_hash['lyrics'])
    refute_match(/original verses/, cover.params_hash['lyrics'])
  end

  # No reply target → no resolution attempted, lyrics stays as args said
  # (empty here). Down-stream, `resolve_cover_prompt` will pick topic/title.
  def test_no_reply_target_leaves_lyrics_empty
    make_song(task_type: 'suno_generate', external_id: 'src-task-4',
              title: 'Untouched', lyrics: 'must not be reused')

    call_tool({ 'style' => 'ambient', 'title' => 'New', 'topic' => 'про закат' })

    cover = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last
    assert_equal '', cover.params_hash['lyrics']
    assert_equal 'про закат', cover.params_hash['topic']
  end

  # Reply target points at a bot message with no bg_task_external_id (e.g.
  # a bot text reply, not a song). Resolution must skip cleanly without
  # crashing or polluting lyrics.
  def test_reply_to_non_song_bot_message_does_not_resolve_lyrics
    msg_id = 71005
    make_bot_audio_msg(message_id: msg_id, body: 'просто текст бота',
                       bg_task_external_id: nil)

    call_tool({ 'style' => 'jazz', 'title' => 'X' }, reply_to_message_id: msg_id)

    cover = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last
    assert_equal '', cover.params_hash['lyrics']
  end

  # Source task whose `result` is malformed/non-Array JSON must not raise —
  # resolution falls through silently and lyrics stays empty. Guards
  # against schema drift in older rows.
  def test_malformed_source_result_does_not_crash_and_leaves_lyrics_empty
    BackgroundTask.create!(
      task_type: 'suno_cover_audio', chat_id: CHAT, max_attempts: 60,
      status: 'done', external_id: 'src-task-6',
      params: { title: 'Bad', user_uid: 1 }.to_json,
      result: 'not-json-at-all'
    )
    msg_id = 71006
    make_bot_audio_msg(message_id: msg_id, body: '[песня: Bad]',
                       bg_task_external_id: 'src-task-6')

    call_tool({ 'style' => 'jazz', 'title' => 'X' }, reply_to_message_id: msg_id)

    cover = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last
    assert_equal '', cover.params_hash['lyrics']
  end
  # --- retry_of_task_id: re-run a failed cover with the same source ---

  def make_failed_cover(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'failed', forum_thread_id: nil)
    BackgroundTask.create!(task_type: task_type, chat_id: chat_id, max_attempts: 60, status: status,
                           params: { upload_url: 'https://api.telegram.org/file/botX/music/file_1667.mp3',
                                     upload_file_id: 'FID-1667', style: 'rhythm and blues', title: 'Остаться собой',
                                     lyrics: "[Verse]\nСколько печальных историй", topic: '', instrumental: false,
                                     model: 'V5_5', forum_thread_id: forum_thread_id, user_uid: @user.uid }.to_json)
  end

  def call_retry(args, forum_thread_id: nil)
    ctx = { chat_id: CHAT, user: @user, reply_to_message_id: nil, audio: nil,
            forum_thread_id: forum_thread_id }
    @tool.handler.call(args, ctx)
  end

  def test_retry_of_failed_cover_copies_source_and_params
    src = make_failed_cover
    call_retry({ 'retry_of_task_id' => src.id, 'style' => '', 'title' => '', 'lyrics' => '', 'topic' => '', 'upload_url' => '' })
    cover = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').last
    p = cover.params_hash
    assert_equal 'https://api.telegram.org/file/botX/music/file_1667.mp3', p['upload_url']
    assert_equal 'FID-1667', p['upload_file_id'], 'file_id carried over so the handler can refresh the link'
    assert_equal 'rhythm and blues', p['style']
    assert_equal 'Остаться собой', p['title']
    assert_match(/Сколько печальных историй/, p['lyrics'])
    assert_equal 'V5_5', p['model'], 'a retry keeps the failed task\'s model unless overridden'
    assert_equal src.id, p['retry_of_task_id']
  end

  def test_retry_explicit_args_override_source_params
    src = make_failed_cover
    call_retry({ 'retry_of_task_id' => src.id, 'style' => 'chicago blues', 'title' => '' })
    p = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').last.params_hash
    assert_equal 'chicago blues', p['style']
    assert_equal 'Остаться собой', p['title']
  end

  def test_failed_audio_retries_require_same_owner_and_exact_forum
    %w[cover_audio add_vocals].each do |name|
      tool = Agent::ToolRegistry.find(name)
      source = make_failed_cover(task_type: "suno_#{name}", forum_thread_id: 81)
      args = { 'retry_of_task_id' => source.id }
      ctx = { chat_id: CHAT, user: @user, forum_thread_id: 81 }
      [ctx.merge(forum_thread_id: nil), ctx.merge(forum_thread_id: 91),
       ctx.merge(user: OpenStruct.new(uid: 22, role: 'admin')), ctx.merge(user: nil),
       ctx.merge(user_initiated: false), ctx.merge(requester_uid: 22)].each do |other|
        assert_match(/повторять нечего/, tool.handler.call(args, other))
      end
      assert_match(/повторять нечего/, tool.handler.call(args.merge('upload_url' => 'https://other.invalid'), ctx))
      refute BackgroundTask.where(chat_id: CHAT, task_type: source.task_type, status: 'pending').exists?
      task = BackgroundTask.find(tool.handler.call(args, ctx).task_id)
      assert_equal 81, task.params_hash['forum_thread_id']
      assert_equal source.params_hash['upload_file_id'], task.params_hash['upload_file_id']
      task.mark_failed!('submit_outcome_unknown')
      [source.id, task.id].each do |id|
        assert_match(/списать кредиты/, tool.handler.call({ 'retry_of_task_id' => id }, ctx))
      end
    end
  end

  def test_harness_respects_explicit_voice_despite_other_voices_in_user_text
    %w[cover_audio add_vocals].each do |name|
      tool = Agent::ToolRegistry.find(name)
      ctx = { chat_id: CHAT, user: @user, harness: true, request_text: 'Сделай с женским вокалом' }
      args = { 'upload_url' => 'https://example.com/song.mp3', 'style' => 'blues', 'vocal_gender' => 'm' }
      assert_equal 'm', BackgroundTask.find(tool.handler.call(args, ctx).task_id).params_hash['vocal_gender']
    end
  end

  def test_retry_rejects_other_chat_non_failed_and_non_cover_tasks
    [make_failed_cover(chat_id: -999), make_failed_cover(status: 'done'),
     make_failed_cover(task_type: 'suno_add_vocals')].each do |src|
      result = call_retry({ 'retry_of_task_id' => src.id })
      assert_kind_of String, result
      assert_match(/повторять нечего/, result, "task #{src.id} (#{src.chat_id}/#{src.status}/#{src.task_type}) must be rejected")
    end
    assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').count
  end

  def test_attached_audio_file_id_is_saved_for_link_refresh
    TelegramFile.singleton_class.send(:alias_method, :__public_url_cov, :public_url)
    TelegramFile.singleton_class.send(:define_method, :public_url) { |_api, _fid, chat_id: nil| 'https://api.telegram.org/file/botX/a.mp3' }
    ctx = { chat_id: CHAT, user: @user, reply_to_message_id: nil, api: Object.new,
            audio: { file_id: 'NEW-FID', title: 'Демо' }, audio_source: :message }
    @tool.handler.call({ 'style' => 'jazz', 'title' => 'Демо (jazz)', 'upload_url' => '' }, ctx)
    p = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').last.params_hash
    assert_equal 'NEW-FID', p['upload_file_id']
    assert_equal 'https://api.telegram.org/file/botX/a.mp3', p['upload_url']
  ensure
    TelegramFile.singleton_class.send(:alias_method, :public_url, :__public_url_cov) rescue nil
    TelegramFile.singleton_class.send(:remove_method, :__public_url_cov) rescue nil
  end
  # Review #2: a failed task stays 'failed' forever — a second retry of the
  # same task (user "повтори" + a cron intention from a rate-limited retry)
  # must be refused, or Suno bills both.
  def test_second_retry_of_same_failed_task_is_refused_while_first_is_pending_or_done
    src = make_failed_cover
    call_retry({ 'retry_of_task_id' => src.id })
    first = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').last
    refute_nil first

    result = call_retry({ 'retry_of_task_id' => src.id })
    assert_match(/уже в работе \(task ##{first.id}\)/, result)
    first.update_columns(status: 'done')
    result = call_retry({ 'retry_of_task_id' => src.id })
    assert_match(/уже сделан \(task ##{first.id}\)/, result)
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').where.not(id: src.id).count
  end

  # Negative control: if the earlier retry itself failed, retrying again is fine.
  def test_retry_allowed_again_after_previous_retry_failed
    src = make_failed_cover
    call_retry({ 'retry_of_task_id' => src.id })
    BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').last.update_columns(status: 'failed')
    call_retry({ 'retry_of_task_id' => src.id })
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').count
  end

  def test_add_vocals_second_retry_of_same_failed_task_is_refused
    src = make_failed_cover(task_type: 'suno_add_vocals')
    tool = Agent::ToolRegistry.find('add_vocals')
    ctx = { chat_id: CHAT, user: @user, reply_to_message_id: nil, audio: nil }
    tool.handler.call({ 'retry_of_task_id' => src.id }, ctx)
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_add_vocals', status: 'pending').count
    result = tool.handler.call({ 'retry_of_task_id' => src.id }, ctx)
    assert_match(/уже в работе/, result)
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_add_vocals', status: 'pending').count
  end

  def test_add_vocals_retry_with_new_language_discards_old_lyrics
    source = make_failed_cover(task_type: 'suno_add_vocals')
    source.update!(params: source.params_hash.merge('lyrics' => 'Old English lyrics', 'language' => 'English',
                                                    'request' => 'Sing in English').to_json)
    Agent::ToolRegistry.find('add_vocals').handler.call(
      { 'retry_of_task_id' => source.id, 'language' => 'German' },
      { chat_id: CHAT, user: @user, request_text: 'Подпой на немецком' }
    )
    retry_params = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_add_vocals', status: 'pending').last.params_hash
    assert_nil retry_params.fetch('lyrics')
    assert_equal 'German', retry_params['language']
    assert_equal 'Подпой на немецком', retry_params['request']
  end

  def test_add_vocals_plain_retry_retains_legacy_lyrics_in_theme
    source = make_failed_cover(task_type: 'suno_add_vocals')
    words = "[Verse]\nWir spielen im Licht."
    fields = source.params_hash.except('lyrics').merge('theme' => words)
    source.update!(params: fields.to_json)
    Agent::ToolRegistry.find('add_vocals').handler.call(
      { 'retry_of_task_id' => source.id }, { chat_id: CHAT, user: @user }
    )
    retry_params = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_add_vocals', status: 'pending').last.params_hash
    refute retry_params.key?('lyrics')
    assert_equal words, retry_params['theme']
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

  def test_unavailable_model_is_refused_before_anything_is_created
    result = @tool.handler.call({ 'style' => 'jazz', 'title' => 'X', 'upload_url' => 'https://example.com/a.mp3', 'model' => 'V4' },
                                { chat_id: CHAT, user: @user })
    assert_match(/"V4" нет/, result)
    assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio').count
  end

  def test_max_mode_is_a_separate_choice_for_each_upload
    %w[cover_audio add_vocals].each do |name|
      tool = Agent::ToolRegistry.find(name)
      assert tool.parameters['max_mode'][:optional]
      args = { 'upload_url' => 'https://example.com/a.mp3', 'model' => 'v6_1', 'max_mode' => true }
      result = tool.handler.call(args, { chat_id: CHAT, user: @user })
      task = BackgroundTask.find(result.task_id)
      assert_equal ['V6_1', true], task.params_hash.values_at('model', 'max_mode')
      task.update!(status: 'failed')
      retry_result = tool.handler.call({ 'retry_of_task_id' => task.id }, { chat_id: CHAT, user: @user })
      assert_equal ['V6_1', false], BackgroundTask.find(retry_result.task_id).params_hash.values_at('model', 'max_mode')
    end
  end

  def test_max_mode_checks_inherited_model_before_deferral
    src = make_failed_cover
    with_rate_limited_suno do
      assert_match(/Max Mode.*V5_5/, call_retry({ 'retry_of_task_id' => src.id, 'max_mode' => true }))
      result = call_tool({ 'model' => 'V6_1', 'max_mode' => true })
      assert_includes result.deferred_intent, 'model=V6_1, max_mode=true'
    end
  end

  def test_retry_explicit_model_overrides_the_failed_tasks_model
    src = make_failed_cover # model V5_5
    call_retry({ 'retry_of_task_id' => src.id, 'model' => 'v6' })
    assert_equal 'V6', BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').last.params_hash['model']
  end

  # A model copied from an old task that settings no longer allow is not the
  # agent's mistake — the retry proceeds on the default instead of failing.
  def test_retry_with_inherited_model_no_longer_allowed_uses_default
    src = make_failed_cover
    src.update_columns(params: src.params_hash.merge('model' => 'V3_5').to_json)
    result = call_retry({ 'retry_of_task_id' => src.id })
    refute_match(/нет\. Доступные/, result.to_s)
    assert_nil BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_audio', status: 'pending').last.params_hash['model']
  end

  def test_rate_limited_deferrals_keep_model_for_cover_and_add_vocals
    ctx = { chat_id: CHAT, user: @user }
    with_rate_limited_suno do
      cover = @tool.handler.call({ 'style' => 'jazz', 'title' => 'X', 'upload_url' => 'https://example.com/a.mp3', 'model' => 'V6' }, ctx)
      assert_match(/model=V6/, cover.deferred_intent)
      vocals = Agent::ToolRegistry.find('add_vocals').handler.call(
        { 'theme' => 'x', 'style' => 's', 'title' => 'T', 'upload_url' => 'https://example.com/a.mp3', 'model' => 'V5_5' }, ctx)
      assert_match(/model=V5_5/, vocals.deferred_intent)
    end
  end
end
