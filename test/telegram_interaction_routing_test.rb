require_relative 'test_helper'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)
require 'telegram/bot'
require_relative '../lib/admin_menu'
require_relative '../lib/access_request'
require_relative '../lib/message_responder'
require_relative '../lib/bot_dispatcher'

class TelegramInteractionRoutingTest < BotTest
  GROUP = -100318
  OTHER_GROUP = -100319
  OWNER = 442
  MEMBER = 443

  class Api
    attr_reader :replies

    def initialize
      @replies = []
    end

    def get_me
      OpenStruct.new(username: 'my_test_bot')
    end

    def send_message(**params)
      @replies << params
      { 'message_id' => 80 + @replies.size }
    end
  end

  def setup
    super
    @bot = OpenStruct.new(api: Api.new)
    [GROUP, OTHER_GROUP].each do |id|
      Chat.create!(chat_id: id, chat_type: 'supergroup', authorized: true, audio: false)
    end
    User.create!(uid: OWNER, role: 'admin')
  end

  def incoming_message(text, id:, mention: false, edit_date: nil, date: Time.now.to_i,
                       uid: MEMBER, chat_id: GROUP, type: 'supergroup')
    entities = if mention
      prefix = text.split('@', 2).first
      [{ type: 'mention', offset: prefix.encode('UTF-16LE').bytesize / 2,
         length: text.match(/@[a-z0-9_]+/i).to_s.length }]
    else
      []
    end
    topic = { message_thread_id: 17, is_topic_message: true } if type == 'supergroup'
    chat = { id: chat_id, type: type }
    chat[:is_forum] = true if topic
    Telegram::Bot::Types::Message.new({
      message_id: id, date: date, edit_date: edit_date, **(topic || {}),
      chat: chat,
      from: { id: uid, first_name: 'User', is_bot: false },
      text: text, entities: entities
    }.compact)
  end

  def capture_agent(post: ->(&work) { work.call; true })
    real = Commands::GptChat.method(:new)
    calls = []
    factory = ->(ctx) do
      command = real.call(ctx)
      command.define_singleton_method(:execute) do |turn: nil|
        calls << ctx
        CommandResult.none
      end
      command
    end
    Commands::GptChat.stub(:new, factory) do
      TelegramReplyControls::POOL.stub(:post, post) { yield calls }
    end
    calls
  end

  def test_explicit_telegram_mention_matches_username_and_uses_utf16_entity_offsets
    calls = capture_agent do
      [
        incoming_message('😀 @MY_TEST_BOT объясни', id: 1, mention: true),
        incoming_message('@other_bot объясни', id: 2, mention: true),
        incoming_message('@my_test_bot как строка без Telegram entity', id: 3),
        incoming_message('/unrelated @my_test_bot', id: 15, mention: true)
      ].each { |incoming| BotDispatcher.handle_message(@bot, incoming) }
    end

    assert_equal [1], calls.map { |ctx| ctx.message.message_id }
    assert_equal '😀  объясни', calls.first.bot_mention
    assert_equal '😀 @MY_TEST_BOT объясни', Message.find_by!(chat_id: GROUP, message_id: 1).body
  end

  def test_an_edit_that_adds_mention_dispatches_once_and_updates_history
    now = Time.now.to_i
    calls = capture_agent do
      inputs = [
        incoming_message('Что есть?', id: 4),
        incoming_message('@my_test_bot Что есть?', id: 4, mention: true, edit_date: now),
        incoming_message('@my_test_bot Что есть?', id: 4, mention: true, edit_date: now),
        incoming_message('Что есть?', id: 4, edit_date: now + 1),
        incoming_message('@my_test_bot Другой вопрос?', id: 4, mention: true, edit_date: now + 2),
        incoming_message('Поздний устаревший апдейт', id: 4, edit_date: now + 1)
      ]
      inputs.each { |incoming| BotDispatcher.handle_message(@bot, incoming) }
    end

    assert_equal ['Что есть?'], calls.map(&:bot_mention)
    rows = Message.where(chat_id: GROUP, message_id: 4, role: 'user')
    assert_equal 1, rows.count
    assert_equal '@my_test_bot Другой вопрос?', rows.first.body
    assert rows.first.telegram_mention_seen
  end

  def test_only_a_fresh_mention_edit_can_dispatch_in_the_startup_replay_window
    startup = MessageResponder::PROCESS_START
    old = startup.to_i - 3600
    calls = Time.stub(:now, startup) do
      capture_agent do
        BotDispatcher.handle_message(@bot, incoming_message('Старое сообщение', id: 21, date: old))
        BotDispatcher.handle_message(@bot, incoming_message('Другое старое сообщение', id: 22, date: old))
        BotDispatcher.handle_message(@bot, incoming_message('@my_test_bot Не запускай', id: 21, date: old,
                                                            mention: true, edit_date: old + 10))
        BotDispatcher.handle_message(@bot, incoming_message('@my_test_bot Новый вопрос', id: 22, date: old,
                                                            mention: true, edit_date: startup.to_i))
      end
    end

    assert_equal [22], calls.map { |ctx| ctx.message.message_id }
    assert_equal '@my_test_bot Не запускай', Message.find_by!(chat_id: GROUP, message_id: 21).body
  end

  def test_editing_a_message_that_already_mentioned_the_bot_does_not_dispatch
    calls = capture_agent do
      BotDispatcher.handle_message(@bot, incoming_message('@my_test_bot Тут?', id: 5, mention: true))
      BotDispatcher.handle_message(@bot, incoming_message('@my_test_bot Ты тут?', id: 5, mention: true, edit_date: Time.now.to_i))
    end

    assert_equal ['Тут?'], calls.map(&:bot_mention)
    assert_equal '@my_test_bot Ты тут?', Message.find_by!(chat_id: GROUP, message_id: 5).body
  end

  def test_hours_is_admin_only_and_wraps_midnight_per_group
    BotDispatcher.handle_message(@bot, incoming_message('/hours 23:00-08:00', id: 6))
    assert_nil Chat.find(GROUP).quiet_hours
    assert_match(/администратор/, @bot.api.replies.last.fetch(:text))

    BotDispatcher.handle_message(@bot, incoming_message('/hours 23:00-08:00', id: 7, uid: OWNER))
    assert_equal 17, @bot.api.replies.last.fetch(:message_thread_id)
    incoming = incoming_message('бот вопрос', id: 8)
    assert TelegramQuietHours.quiet?(incoming, now: Time.utc(2025, 6, 1, 21, 0))
    assert TelegramQuietHours.quiet?(incoming, now: Time.utc(2025, 6, 2, 4, 59))
    refute TelegramQuietHours.quiet?(incoming, now: Time.utc(2025, 6, 2, 5, 0))
    refute TelegramQuietHours.quiet?(incoming_message('бот вопрос', id: 8, chat_id: OTHER_GROUP), now: Time.utc(2025, 6, 1, 21, 0))

    BotDispatcher.handle_message(@bot, incoming_message('/hours off', id: 9, uid: OWNER))
    assert_nil Chat.find(GROUP).quiet_hours
  end

  def test_hours_handles_basic_groups_and_an_explicit_timezone
    BotDispatcher.handle_message(@bot, incoming_message('/hours 23-8 UTC', id: 13, uid: OWNER,
                                                        chat_id: OTHER_GROUP, type: 'group'))
    incoming = incoming_message('бот вопрос', id: 14, chat_id: OTHER_GROUP, type: 'group')
    assert TelegramQuietHours.quiet?(incoming, now: Time.utc(2025, 6, 2, 7, 59))
    refute TelegramQuietHours.quiet?(incoming, now: Time.utc(2025, 6, 2, 8))
    refute @bot.api.replies.last.key?(:message_thread_id)
  end

  def test_a_queued_reply_checks_quiet_hours_again_before_running
    work = nil
    paused = false
    post = ->(&job) { work = job; true }
    incoming = incoming_message('@my_test_bot объясни', id: 24, mention: true)
    calls = capture_agent(post: post) do
      TelegramQuietHours.stub(:quiet?, ->(_) { paused }) do
        MessageResponder.new(bot: @bot, message: incoming, async_ai: true).respond
        refute_nil work
        paused = true
        work.call
      end
    end

    assert_empty calls
    assert_equal '@my_test_bot объясни', Message.find_by!(chat_id: GROUP, message_id: 24).body
  end

  def test_quiet_hours_store_addressed_messages_without_generating_a_reply
    clock = Time.utc(2025, 6, 1, 21, 0)
    BotDispatcher.handle_message(@bot, incoming_message('/hours 23-8', id: 10, uid: OWNER))
    calls = Time.stub(:now, clock) do
      capture_agent do
        BotDispatcher.handle_message(@bot, incoming_message('@my_test_bot объясни', id: 11, mention: true))
        BotDispatcher.handle_message(@bot, incoming_message('/hours', id: 12, uid: OWNER))
      end
    end

    assert_empty calls
    assert_equal '@my_test_bot объясни', Message.find_by!(chat_id: GROUP, message_id: 11).body
    assert_match(/23:00–08:00/, @bot.api.replies.last.fetch(:text))
  end
end
