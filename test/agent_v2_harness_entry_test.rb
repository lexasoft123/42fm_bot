require_relative 'test_helper'
require 'ostruct'
require 'telegram/bot'
require_relative '../lib/settings'
require_relative '../lib/admin_menu'
require_relative '../lib/message_responder'
require_relative '../lib/agent_v2/harness'
require_relative '../lib/agent/tools/cancel_task'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

class HarnessEntryTest < BotTest
  CHAT = -721
  UID = 115

  def setup
    super
    Settings.instance_variable_set(:@_settings, OpenStruct.new(
      chat_gpt: { 'context_messages_size' => 10 }, telegram: { 'token' => '42:fake' },
      auth: { 'super_admins' => [] }, voice_messages: { 'max_letters' => 500 }
    ))
    @chat = Chat.create!(chat_id: CHAT, agent_engine: 'harness')
    @user = User.create!(uid: UID, role: 'admin')
    @id = 100
    @requests = []
  end

  def request(text, topic: nil, forum: false, type: 'supergroup', live_engine: false, **options)
    incoming = OpenStruct.new(
      text: text, message_id: @id += 1, date: Time.now.to_i,
      chat: OpenStruct.new(id: CHAT, type: type, is_forum: forum),
      from: OpenStruct.new(id: UID, is_bot: false, first_name: 'John'),
      message_thread_id: topic, **options
    )
    responder = MessageResponder.new(bot: nil, message: incoming, radio: nil)
    responder.define_singleton_method(:report_response_error) { |error| raise error }
    responder.define_singleton_method(:deliver_response) { |result| result }
    return responder.respond if live_engine

    factory = lambda do |**kwargs|
      @requests << kwargs
      OpenStruct.new(run: 'answered')
    end
    AgentV2::Harness.stub(:new, factory) { responder.respond }
  end

  def task(text, owner: UID, topic: nil)
    params = { origin_user_id: owner, forum_thread_id: topic, request: text }
    BackgroundTask.create!(chat_id: CHAT, task_type: 'image_generate', params: params.to_json)
  end

  def test_real_harness_receives_reply_chain_and_no_unrelated_history_or_second_provider_call
    Message.create!(chat_id: CHAT, message_id: 17, user_uid: UID, role: 'user', body: 'unrelated')
    Message.create!(chat_id: CHAT, message_id: 18, user_uid: UID, role: 'user', body: 'original question')
    Message.create!(chat_id: CHAT, message_id: 19, role: 'bot', body: 'response', reply_to_message_id: 18)
    target = OpenStruct.new(message_id: 19, from: OpenStruct.new(id: 42),
                            chat: OpenStruct.new(id: CHAT), text: 'response')
    calls = []
    factory = lambda do |messages, **|
      Object.new.tap do |provider|
        provider.define_singleton_method(:call_raw) do |tools:, **|
          calls << [messages, tools]
          { 'choices' => [{ 'message' => { 'role' => 'assistant', 'content' => 'Answer' }, 'finish_reason' => 'stop' }] }
        end
      end
    end
    GptMaster.stub(:resolve_setting, { api_type: 'openai' }) do
      GptMaster.stub(:new, factory) do
        result = request('бот проверь ещё', live_engine: true, reply_to_message: target)
        assert_equal 'Answer', result.payload
      end
    end
    assert_equal 1, calls.size
    messages, tools = calls.first
    assert_equal ['load_tools'], tools.map { |tool| AgentV2::Tools.tool_name(tool) }
    payload = JSON.parse(messages.first[:content])
    assert_equal 'проверь ещё', payload.fetch('request')
    assert_equal ['original question', 'response'], payload.fetch('replies').map { |r| r.fetch('msg') }
    refute_includes messages.to_json, 'unrelated'
  end

  def test_pending_audio_binds_a_single_verified_upload_to_the_original_topic
    Message.create!(chat_id: CHAT, message_id: 50, user_uid: UID, role: 'user',
                    message_thread_id: 4, body: 'Cover Me')
    register = -> { PendingAudioRequest.register(chat_id: CHAT, uid: UID, text: 'Cover Me', message_id: 50, tool: 'cover_audio') }
    upload = { audio: OpenStruct.new(file_id: 'incoming'), type: 'private', forum: true }
    register.call
    request(nil, **upload, topic: 8)
    assert_empty @requests
    register.call
    request(nil, **upload, topic: 4, forward_origin: Object.new)
    assert_empty @requests
    request(nil, **upload, topic: 4)
    request(nil, **upload, topic: 4)
    assert_equal ['Cover Me'], @requests.map { |turn| turn[:text] }
    assert_equal 'incoming', @requests.first.dig(:audio, :file_id)
  ensure
    PendingAudioRequest.clear(CHAT, UID)
  end

  def test_prose_and_examples_reach_harness_without_implicit_reads_or_writes
    unexpected = ->(*) { flunk 'legacy pre-dispatch called' }
    cases = ['очередь меня достала, что с задачей #8?', 'скажи сколько стоит бензин?',
             'что значит !погода москва', "объясни пример:\nбот запомни x",
             'ты теперь Бобёр', 'найди Алису', 'сколько сообщений за последние 20 минут?',
             'затраты труда?', 'знаниями поделись', 'что такое кости']
    ChatContext::LocalLookup.stub(:resolve, unexpected) do
      ChatHistoryWindow.stub(:answer, unexpected) do
        TtsService.stub(:speak, unexpected) do
          cases.each { |text| assert_equal 'answered', request("Бот #{text}").payload }
        end
      end
    end
    assert_equal cases, @requests.map { |turn| turn[:text] }
    assert_equal cases.map { |text| "Бот #{text}" }, @requests.map { |turn| turn[:original_request_text] }
    assert_equal 0, Phrase.count
    assert_equal 0, Knowledge.count
  end

  def test_explicit_commands_remain_available_and_check_admin_and_forum_scope
    spoken = []
    TtsService.stub(:speak, ->(text, **) { spoken << text; 'example.ogg' }) do
      assert_equal :voice, request('бот скажи: 2026 Привет').type
      assert_equal :voice, request('бот зачитай текст').type
    end
    assert_equal ['2026 Привет', 'текст'], spoken
    writes = []
    KnowledgeBase.stub(:add, ->(**attrs) { writes << attrs }) do
      request('бот запомни John Doe')
      request('бот запомни General', forum: true)
      request('бот запомни Topic', forum: true, topic: 55)
      @user.update!(role: 'member')
      request('бот запомни Member')
    end
    assert_equal ['John Doe'], writes.map { |attrs| attrs[:content] }
    assert_empty @requests
  end

  def test_queue_does_not_mark_unknown_delivery_as_success
    job = task('visible')
    job.mark_done!({}, delivery_status: 'unknown')
    listing = request('бот очередь').payload
    assert_includes listing, 'доставка неизвестна'
    refute_includes listing, '✅'
    refute_includes listing, 'завершена'
  end

  def test_queue_and_cancellation_bind_verified_sender_and_topic
    own = task('visible', topic: 8)
    other = task('hidden owner', owner: UID + 1, topic: 8)
    task('hidden topic', topic: 9)
    task('general')
    listing = request('бот очередь', topic: 8, forum: true).payload
    assert_includes listing, 'visible'
    refute_match(/hidden|general/, listing)
    assert_includes listing, 'активных: 1'
    general = request('бот задачи', forum: true).payload
    assert_includes general, 'general'
    refute_match(/hidden|visible/, general)
    request("бот отмени задачу ##{other.id}", topic: 8, forum: true)
    assert_equal 'pending', other.reload.status
    request("бот отмени задачу ##{own.id}", topic: 8, forum: true)
    assert_equal 'cancelled', own.reload.status
    assert_empty @requests
  end

  def test_forwarded_or_anonymous_message_does_not_authorize_command_or_history
    own = task('private')
    target = OpenStruct.new(message_id: 50, chat: OpenStruct.new(id: CHAT), text: 'private')
    request("бот отмени задачу ##{own.id}", forward_origin: Object.new, reply_to_message: target)
    request('бот задачи', sender_chat: OpenStruct.new(id: CHAT), reply_to_message: target)
    assert_equal 'pending', own.reload.status
    forwarded, anonymous = @requests
    assert forwarded[:forwarded]
    assert_equal UID, forwarded[:requester_uid]
    assert_nil anonymous[:requester_uid]
    [forwarded, anonymous].each do |turn|
      assert_includes turn[:excluded_tools], 'schedule_wakeup'
      assert_equal '[]', turn[:context]
      assert_nil turn[:reply_to_message_id]
    end
  end

  def test_only_explicit_same_scope_attachments_reach_the_turn
    Message.create!(chat_id: CHAT, message_id: 18, user_uid: UID, role: 'user',
                    body: 'old', attachment_file_id: 'implicit')
    target = OpenStruct.new(message_id: 50, message_thread_id: 4, chat: OpenStruct.new(id: CHAT),
                            text: 'visible', audio: OpenStruct.new(file_id: 'sound'))
    request('бот привет', forum: true, topic: 4, reply_to_message: target)
    target.photo = [OpenStruct.new(file_id: 'secret')]
    TelegramFile.stub(:download_image, ->(*) { flunk 'out of scope download' }) do
      request('бот привет', forum: true, reply_to_message: target)
      target.chat.id = CHAT - 1
      request('бот привет', reply_to_message: target)
    end
    visible, *hidden = @requests
    assert_equal 'sound', visible[:audio][:file_id]
    assert_includes visible[:context], 'visible'
    hidden.each do |turn|
      assert_nil turn[:audio]
      assert_empty turn[:video_references]
      assert_nil turn[:reply_to_message_id]
      refute_includes turn[:context], 'visible'
    end
  end
end
