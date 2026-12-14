require_relative 'test_helper'
require 'telegram/bot'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)
require_relative '../lib/app_configurator'
require_relative '../lib/telegram_reply_progress'
require_relative '../lib/bot_dispatcher'

class TelegramTurnCommandsTest < BotTest
  class FakeApi
    attr_reader :messages, :edits, :pins

    def initialize
      @messages = []
      @edits = []
      @pins = []
    end

    def send_message(**params)
      @messages << params
      { 'message_id' => 100 + @messages.size }
    end

    def edit_message_text(**params)
      @edits << params
      true
    end

    def pin_chat_message(**params)
      @pins << params
      true
    end
  end

  def telegram_message(id, text, author: 7, topic: 55, reply_to: nil)
    Telegram::Bot::Types::Message.new(
      message_id: id, text: text, date: Time.now.to_i, message_thread_id: topic,
      chat: { id: -1001, type: 'supergroup', is_forum: true },
      from: { id: author, first_name: 'User', is_bot: false },
      **(reply_to ? { reply_to_message: reply_to } : {})
    )
  end

  def test_corrections_are_scoped_replay_safe_and_force_interrupts_at_provider_checkpoint
    Chat.create!(chat_id: -1001, authorized: true)
    api = FakeApi.new
    bot = Struct.new(:api).new(api)
    source = telegram_message(5, 'бот объясни')
    TelegramReplyControls::POOL.stub(:post, ->(&work) { work.call; true }) do
      TelegramReplyControls.start(source) do |turn|
        progress = TelegramReplyProgress.new(api: api, chat_id: -1001, thread_id: 55, message_id: 5, turn: turn)
        progress.open_corrections
        queued = telegram_message(12, 'бот объясни ещё')
        status = TelegramReplyControls.start(queued) do |next_turn|
          next_turn.open_corrections
          refute next_turn.correction_pending?
        end
        assert_equal :queued, status
        BotDispatcher.dispatch(bot, telegram_message(6, '/update другой автор', author: 8))
        BotDispatcher.dispatch(bot, telegram_message(7, '/update другая тема', topic: 56))
        BotDispatcher.dispatch(bot, telegram_message(10, '/update не начался', reply_to: queued))
        refute progress.correction_pending?
        assert_match(/нет активного ответа/, api.messages.last.fetch(:text))

        update = telegram_message(8, '/update короче')
        BotDispatcher.dispatch(bot, update)
        BotDispatcher.dispatch(bot, update)
        assert_equal 1, Message.where(chat_id: -1001, message_id: 8).count
        assert_equal :continued, catch(:telegram_answer_corrected) {
          progress.during_provider_request { progress.checkpoint!; :continued }
        }

        turn.preview_id = 90
        preview = telegram_message(90, 'Думаю…')
        BotDispatcher.dispatch(bot, telegram_message(9, '/update_force без вступления', reply_to: preview))
        assert_nil catch(:telegram_answer_corrected) {
          progress.during_provider_request { progress.checkpoint!; flunk 'obsolete stream was not interrupted' }
        }
        assert_equal ['короче', 'без вступления'], progress.finish_corrections
        assert_empty progress.finish_corrections
        assert_equal :inactive, TelegramReplyControls.correct(source, 'поздно', force: false)
      end
    end
    assert_equal 5, api.messages.size
  end

  def test_progress_accepts_corrections_before_the_runner_starts
    source = telegram_message(5, 'бот объясни')
    turn = TelegramReplyControls::Turn.new(source)
    progress = TelegramReplyProgress.new(api: FakeApi.new, chat_id: -1001, thread_id: 55, message_id: 5, turn: turn)

    progress.track do
      assert_equal :accepted, turn.correct('Короче', force: false)
      assert_equal ['Короче'], progress.finish_corrections
    end
  end

  def test_pin_updates_the_admin_configured_message_in_its_own_topic
    chat = Chat.create!(chat_id: -1001, authorized: true)
    User.create!(uid: 7, role: 'admin')
    api = FakeApi.new
    bot = Struct.new(:api).new(api)
    assert TelegramTurnCommands.handle(bot, telegram_message(5, '/getpinned'))
    assert_equal [101, 55], chat.reload.attributes.values_at('activity_pin_message_id', 'activity_pin_thread_id')
    assert_equal [{ chat_id: -1001, message_id: 101, disable_notification: true }], api.pins
    assert_nil TelegramPinnedActivity.for(api: api, chat_id: -1001, thread_id: 56)

    pin = TelegramPinnedActivity.for(api: api, chat_id: -1001, thread_id: 55)
    pin.update('Думаю…', now: 1)
    pin.update('Читаю страницу…', now: 2)
    pin.update('Читаю страницу…', now: 6)
    pin.finish
    assert_equal ['Думаю…', 'Читаю страницу…', TelegramPinnedActivity::IDLE], api.edits.map { |edit| edit[:text] }
    assert api.edits.all? { |edit| edit[:message_id] == 101 }

    active = TelegramPinnedActivity.for(api: api, chat_id: -1001, thread_id: 55)
    active.update('Думаю…', now: 12)
    assert TelegramTurnCommands.handle(bot, telegram_message(6, '/setpinned off'))
    assert_nil chat.reload.activity_pin_message_id
    active.finish
    active.update('Статус больше не должен обновляться', now: 18)
    assert_equal({ chat_id: -1001, message_id: 101, text: TelegramPinnedActivity::DISABLED }, api.edits.last)
    assert_equal 5, api.edits.size
  end

  def test_replayed_pin_command_is_ignored_and_a_new_pin_retires_the_old_one
    chat = Chat.create!(chat_id: -1001, authorized: true)
    User.create!(uid: 7, role: 'admin')
    api = FakeApi.new
    bot = Struct.new(:api).new(api)
    command = telegram_message(5, '/getpinned')
    assert TelegramTurnCommands.handle(bot, command)
    assert TelegramTurnCommands.handle(bot, command)
    assert_equal [101], api.pins.map { |pin| pin[:message_id] }
    assert_equal 2, api.messages.size
    assert_equal 1, Message.where(chat_id: -1001, message_id: 5, role: 'user').count

    old_pin = TelegramPinnedActivity.for(api: api, chat_id: -1001, thread_id: 55)
    old_pin.update('Думаю…', now: 1)
    assert TelegramTurnCommands.handle(bot, telegram_message(6, '/getpinned', topic: 56))
    old_pin.finish
    assert_equal [103, 56], chat.reload.attributes.values_at('activity_pin_message_id', 'activity_pin_thread_id')
    assert_equal({ chat_id: -1001, message_id: 101, text: TelegramPinnedActivity::DISABLED }, api.edits.last)
  end
end
