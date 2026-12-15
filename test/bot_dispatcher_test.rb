require_relative 'test_helper'
require 'ostruct'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

unless Settings.respond_to?(:auth)
  Settings.singleton_class.send(:define_method, :auth) {
    @auth ||= { 'super_admin_uids' => [] }
  }
  Settings.singleton_class.send(:define_method, :auth=) { |v| @auth = v }
end

require 'telegram/bot'
require_relative '../lib/admin_menu'
require_relative '../lib/bot_dispatcher'
require_relative '../lib/access_request'
require_relative '../lib/message_responder'

# Locks in the security invariant from the admin-menu PR: super-admins bypass
# the chats-table allowlist ONLY in private chats. A regression like dropping
# `&& chat.type == 'private'` from BotDispatcher#authorized? would silently
# auto-authorize the super-admin in any group — these tests would catch it.
class BotDispatcherAuthorizedTest < BotTest
  ME = 9001
  GROUP = -1009999

  def setup
    super
    Settings.auth = { 'super_admin_uids' => [ME] }
  end

  def make_msg(uid:, chat_id:, chat_type:)
    OpenStruct.new(
      from: OpenStruct.new(id: uid),
      chat: OpenStruct.new(id: chat_id, type: chat_type),
    )
  end

  def test_super_admin_private_chat_bypasses_allowlist
    refute Chat.where(chat_id: ME, authorized: true).exists?, 'no chats row should exist'
    msg = make_msg(uid: ME, chat_id: ME, chat_type: 'private')
    assert BotDispatcher.authorized?(msg), 'super-admin private chat must auto-authorize'
  end

  def test_super_admin_in_group_does_NOT_bypass
    msg = make_msg(uid: ME, chat_id: GROUP, chat_type: 'supergroup')
    refute BotDispatcher.authorized?(msg),
           'super-admin in a group chat must NOT bypass the allowlist'
    Chat.create!(chat_id: GROUP, title: 'g', chat_type: 'supergroup', authorized: true, audio: false)
    assert BotDispatcher.authorized?(msg),
           'super-admin in an authorized group chat is allowed via the allowlist'
  end

  def test_non_super_admin_private_chat_requires_allowlist
    other = 12345
    msg = make_msg(uid: other, chat_id: other, chat_type: 'private')
    refute BotDispatcher.authorized?(msg),
           'non-super-admin private chat must NOT auto-authorize'
  end

  def test_authorized_chat_lets_anyone_through
    Chat.create!(chat_id: GROUP, title: 'g', chat_type: 'supergroup', authorized: true, audio: false)
    msg = make_msg(uid: 555, chat_id: GROUP, chat_type: 'supergroup')
    assert BotDispatcher.authorized?(msg)
  end

  def test_unauthorized_chat_drops_message
    Chat.create!(chat_id: GROUP, title: 'g', chat_type: 'supergroup', authorized: false, audio: false)
    msg = make_msg(uid: 555, chat_id: GROUP, chat_type: 'supergroup')
    refute BotDispatcher.authorized?(msg)
  end
end

class BotDispatcherReplyControlsTest < BotTest
  def telegram_message(id:, uid: 7, chat_id: -1001, type: 'supergroup', topic: 55, text: nil, reply_to: nil)
    chat = { id: chat_id, type: type }
    chat[:is_forum] = true if type == 'supergroup'
    Telegram::Bot::Types::Message.new(**{
      message_id: id, date: Time.now.to_i, message_thread_id: topic,
      chat: chat, text: text, reply_to_message: reply_to&.to_h,
      from: { id: uid, first_name: 'User', is_bot: false }
    }.compact)
  end

  def test_rich_list_reaches_chat_once_with_all_items_in_order
    items = (1..18).map { |i| { label: '•', blocks: [{ type: 'paragraph', text: "Topic #{i}" }] } }
    intro = { type: 'paragraph', text: [{ type: 'bold', text: 'Бот' }, ' ответь кратко на каждую тему'] }
    msg = telegram_message(id: 99).new(rich_message: { blocks: [intro, { type: 'list', items: items }] })
    jobs = []
    executor = Object.new
    executor.define_singleton_method(:post) { |&job| jobs << job; true }
    BotDispatcher.stub(:authorized?, true) do
      Settings.stub(:telegram, Settings.telegram.merge('reply_streaming' => true)) do
        TelegramReplyControls.stub(:scheduler, TelegramReplyControls::Scheduler.new(executor)) do
          BotDispatcher.dispatch(OpenStruct.new(api: Object.new), msg)
        end
      end
    end
    assert_equal 1, jobs.size
    expected = ['Бот ответь кратко на каждую тему'] + (1..18).map { |i| "• Topic #{i}" }
    assert_equal expected, Message.find_by!(chat_id: -1001, message_id: 99).body.lines(chomp: true)
  end

  def test_rich_reply_target_preserves_visible_text_and_leaves_plain_request_alone
    parent = telegram_message(id: 3).new(rich_message: { blocks: [
      { type: 'paragraph', text: { type: 'url', text: 'Example', url: 'https://example.org' } },
      { type: 'thinking', text: 'private' }
    ] })
    request = telegram_message(id: 4, text: 'Что?', reply_to: parent)
    normalized = TelegramRichInput.normalize(request)
    assert_equal 'Что?', normalized.text
    assert_equal 'Example', normalized.reply_to_message.text
    assert_nil parent.text
  end

  def test_rich_quotes_and_code_do_not_summon_bot
    paragraph = { type: 'paragraph', text: 'Бот привет' }
    [{ type: 'blockquote', blocks: [paragraph] }, { type: 'pre', text: 'Бот привет' },
     { type: 'paragraph', text: { type: 'code', text: 'Бот привет' } }].each do |block|
      message = telegram_message(id: 4).new(rich_message: { blocks: [block] })
      normalized = TelegramRichInput.normalize(message)
      assert_includes normalized.text, 'Бот привет'
      refute Commands::GptChat.addressed?(normalized)
    end
  end

  def test_rich_mentions_follow_utf16_offsets_and_ignore_examples
    bot = { type: 'mention', username: 'testbot', text: '@testbot' }
    other = { type: 'mention', username: 'other', text: '@other' }
    paragraph = { type: 'paragraph', text: ['🎵 ', other, ' ', bot, ' ответь'] }
    blocks = [{ type: 'blockquote', blocks: [paragraph] },
              { type: 'list', items: [{ label: '•', blocks: [paragraph] }] },
              { type: 'pre', text: bot }]
    message = TelegramRichInput.normalize(telegram_message(id: 5).new(rich_message: { blocks: blocks }))
    assert_equal 2, message.entities.size
    TelegramGroupMentions.stub(:bot_username, 'testbot') do
      assert_equal "> 🎵 @other @testbot ответь\n• 🎵 @other  ответь\n```\n@testbot\n```",
                   TelegramGroupMentions.prompt(message, nil)
    end
  end

  def test_old_answer_buttons_are_acknowledged_and_never_dispatch_an_action
    acknowledgements = []
    api = Object.new
    api.define_singleton_method(:answer_callback_query) { |**params| acknowledgements << params }
    bot = OpenStruct.new(api: api)

    AdminMenu::CallbackHandler.stub(:handle, ->(*) { flunk 'old answer button reached admin actions' }) do
      %w[stop retry].each do |action|
        query = OpenStruct.new(id: action, data: "answer:#{action}:#{'a' * 24}", message: telegram_message(id: 9))
        BotDispatcher.handle_callback(bot, query)
      end
    end

    assert_equal %w[stop retry], acknowledgements.map { |params| params.fetch(:callback_query_id) }
    assert_equal ['Эта кнопка больше недоступна.'], acknowledgements.map { |params| params.fetch(:text) }.uniq
  end

  def test_replayed_stop_leaves_the_next_turn_running
    message = telegram_message(id: 6)
    message = Telegram::Bot::Types::Message.new(**message.to_h.merge(text: '/stop'))
    sent = []
    api = Object.new
    api.define_singleton_method(:send_message) { |**params| sent << params; { 'message_id' => 20 } }
    bot = OpenStruct.new(api: api)
    Settings.stub(:telegram, Settings.telegram.merge('reply_streaming' => true)) do
      BotDispatcher.stub(:authorized?, true) do
        TelegramReplyControls::POOL.stub(:post, ->(&work) { work.call; true }) do
          [5, 7].each do |id|
            TelegramReplyControls.start(telegram_message(id: id)) do |turn|
              BotDispatcher.handle_message(bot, message)
              assert_equal id == 5, turn.stopped?
            end
          end
        end
      end
    end
    assert_equal 1, sent.size
    assert_equal 1, Message.where(chat_id: -1001, message_id: 6, role: 'user').count
  end

  def test_shutdown_timeout_leaves_a_durable_notice_without_rerunning_generation
    source = telegram_message(id: 5)
    pool = TelegramReplyControls::POOL
    TelegramReplyControls.stub(:scheduler, TelegramReplyControls::Scheduler.new(pool)) do
      pool.stub(:post, ->(&work) { work.call; true }) do
        TelegramReplyControls.start(source) do |turn|
          dependent = telegram_message(id: 6, reply_to: source)
          assert_equal :queued, TelegramReplyControls.start(dependent) { flunk 'resumed pending turn during shutdown' }
          pool.stub(:shutdown, nil) do
            pool.stub(:wait_for_termination, false) { TelegramReplyControls.drain(0) }
          end
          assert turn.interrupted?
          refute turn.complete!
          jobs = BackgroundTask.where(task_type: 'failure_notice', chat_id: source.chat.id)
          assert_equal [[5, 55], [6, 55]], jobs.map { |job| job.params_hash.values_at('reply_origin', 'forum_thread_id') }.sort
        end
      end
    end
  end

  def test_shutdown_checkpoint_keeps_group_preview_for_the_queued_edit
    source = telegram_message(id: 5)
    pool = TelegramReplyControls::POOL
    recovered = []
    fresh_scheduler = TelegramReplyControls::Scheduler.new(pool)
    TelegramReplyControls.stub(:scheduler, fresh_scheduler) do
      pool.stub(:post, ->(&work) { work.call; true }) do
        TelegramReplyControls.start(source) do |turn|
          progress = TelegramReplyProgress.new(api: nil, chat_id: source.chat.id, thread_id: 55,
                                               message_id: 5, private_chat: false, turn: turn)
          turn.preview_id = 19
          progress.stub(:call, nil) do
            progress.live_reply.stub(:abandon, -> { flunk 'deleted the shutdown recovery target' }) do
              catch(:telegram_answer_stopped) do
                progress.track do
                  TelegramReplyReceipts.stub(:defer_final_edit, ->(chat, origin, attrs, retry_after:) {
                    recovered << [chat, origin, attrs[:message_id]]
                  }) do
                    pool.stub(:shutdown, nil) do
                      pool.stub(:wait_for_termination, false) { TelegramReplyControls.drain(0) }
                    end
                  end
                  progress.checkpoint!
                  flunk 'generation continued after shutdown'
                end
              end
            end
          end
        end
      end
    end
    assert_equal [[source.chat.id, 5, 19]], recovered
  end

  def test_stop_command_is_limited_to_the_running_turns_owner_and_topic
    source = telegram_message(id: 5)
    TelegramReplyControls::POOL.stub(:post, ->(&work) { work.call; true }) do
      assert_equal :started, TelegramReplyControls.start(source) { |turn|
        refute TelegramReplyControls.stop(telegram_message(id: 9, uid: 8), 8)
        refute TelegramReplyControls.stop(telegram_message(id: 9, topic: 56), 7)
        assert TelegramReplyControls.stop(telegram_message(id: 9), 7)
        refute turn.complete!
      }
    end
  end

  def test_independent_topics_run_concurrently_and_saturation_waits
    limit = TelegramReplyControls::MAX_ACTIVE
    executor = Concurrent::FixedThreadPool.new(limit)
    scheduler = TelegramReplyControls::Scheduler.new(executor)
    started = Queue.new
    release = Queue.new
    Timeout.timeout(5) do
      TelegramReplyControls.stub(:scheduler, scheduler) do
        (limit + 1).times do |index|
          source = telegram_message(id: 10 + index, topic: 55 + index)
          assert_equal :started, TelegramReplyControls.start(source) { |turn|
            started << turn.source.message_id
            release.pop
          }
        end
        assert_equal((10...(10 + limit)).to_a, Array.new(limit) { started.pop }.sort)
        assert started.empty?
        duplicate = telegram_message(id: 10 + limit, topic: 55 + limit)
        assert_equal :duplicate, TelegramReplyControls.start(duplicate) { flunk 'duplicate ran' }
        release << true
        assert_equal 10 + limit, started.pop
      end
    end
  ensure
    (limit + 1).times { release << true }
    executor.shutdown
    executor.wait_for_termination(3)
  end

  def test_preview_followups_wait_while_independent_requests_continue
    jobs = []
    executor = Object.new
    executor.define_singleton_method(:post) { |&work| jobs << work; true }
    observed = []
    TelegramReplyControls.stub(:scheduler, TelegramReplyControls::Scheduler.new(executor)) do
      TelegramReplyControls.start(telegram_message(id: 5)) do |first|
        first.preview_id = 20
        preview = telegram_message(id: 20)
        2.times do |index|
          status = TelegramReplyControls.start(telegram_message(id: 21 + index, reply_to: preview)) { |turn| observed << turn.source.message_id }
          assert_equal :queued, status
        end
        assert_empty jobs
        assert_equal :started, TelegramReplyControls.start(telegram_message(id: 30, topic: 56)) { observed << :independent }
        jobs.shift.call
        observed << :parent_delivered
      end
      jobs.shift.call
      assert_equal 1, jobs.size
      jobs.shift.call until jobs.empty?
    end
    assert_equal [:independent, :parent_delivered, 21, 22], observed
  end

  def test_stop_can_target_a_waiting_turn_without_stopping_the_active_answer
    jobs = []
    executor = Object.new
    executor.define_singleton_method(:post) { |&work| jobs << work; true }
    stopped = []
    TelegramReplyControls.stub(:scheduler, TelegramReplyControls::Scheduler.new(executor)) do
      waiting = telegram_message(id: 6)
      TelegramReplyControls.start(telegram_message(id: 5)) do |first|
        TelegramReplyControls.start(waiting) { |second| stopped << second.stopped? }
        refute TelegramReplyControls.stop(telegram_message(id: 7, uid: 8, reply_to: waiting), 8)
        assert TelegramReplyControls.stop(telegram_message(id: 8, reply_to: waiting), 7)
        stopped << first.stopped?
      end
      jobs.shift.call until jobs.empty?
    end
    assert_equal [false, true], stopped
  end

  def test_overlapping_bot_requests_get_real_replies_instead_of_a_busy_notice
    jobs = []
    executor = Object.new
    executor.define_singleton_method(:post) { |&work| jobs << work; true }
    api = Object.new
    sent = []
    api.define_singleton_method(:sendMessage) do |params|
      sent << params
      { 'message_id' => 100 + sent.size }
    end
    bot = OpenStruct.new(api: api)
    settings = Settings.telegram.merge('reply_streaming' => true, 'rich_messages' => false)
    Settings.stub(:telegram, settings) do
      BotDispatcher.stub(:authorized?, true) do
        TelegramReplyControls.stub(:scheduler, TelegramReplyControls::Scheduler.new(executor)) do
          [5, 6].each do |id|
            BotDispatcher.handle_message(bot, telegram_message(id: id, text: 'бот?'))
          end
          assert_equal 1, jobs.size
          assert_empty sent
          jobs.shift.call until jobs.empty?
        end
      end
    end
    assert_equal [5, 6], sent.map { |params| params[:reply_to_message_id] }
    assert_equal ['Я здесь. Чем помочь?'], sent.map { |params| params[:text] }.uniq
    assert_equal [5, 6], Message.where(role: 'bot', chat_id: -1001).order(:message_id).pluck(:reply_to_message_id)
  end

  def test_captionless_audio_rechecks_its_pending_request_after_the_earlier_text_turn
    jobs = []
    executor = Object.new
    executor.define_singleton_method(:post) { |&work| jobs << work; true }
    sent = []
    api = Object.new
    api.define_singleton_method(:sendMessage) { |params| sent << params; { 'message_id' => 80 } }
    bot = OpenStruct.new(api: api)
    text = telegram_message(id: 5, chat_id: 7, type: 'private', topic: nil, text: 'бот?')
    audio = Telegram::Bot::Types::Message.new(**text.to_h.except(:text).merge(
      message_id: 6, audio: { file_id: 'audio', file_unique_id: 'track', duration: 1 }
    ))
    PendingAudioRequest.register(chat_id: 7, uid: 7, text: 'Сделай кавер', message_id: 4, tool: 'cover_audio')

    Settings.stub(:telegram, Settings.telegram.merge('reply_streaming' => true, 'rich_messages' => false)) do
      BotDispatcher.stub(:authorized?, true) do
        TelegramReplyControls.stub(:scheduler, TelegramReplyControls::Scheduler.new(executor)) do
          AudioAttachment.stub(:resolve, ->(*) { flunk 'stale cover started' }) do
            BotDispatcher.handle_message(bot, text)
            BotDispatcher.handle_message(bot, audio)
            assert PendingAudioRequest.pending?(7, 7)
            assert_equal 1, jobs.size
            jobs.shift.call until jobs.empty?
          end
        end
      end
    end
    refute PendingAudioRequest.pending?(7, 7)
    assert_equal [5], sent.map { |params| params[:reply_to_message_id] }
  ensure
    PendingAudioRequest.clear(7, 7)
  end
end

# Unauthorized-chat recording (admin-menu surfacing fix). A group the bot is
# added to must land in the chats table as authorized=false so it can be seen
# and toggled from /admin — WITHOUT notifying admins. Private chats stay owned
# by the AccessRequest /start flow and must NOT be recorded on the drop path.
class BotDispatcherUnauthorizedRecordingTest < BotTest
  GROUP = -1002883573395

  class FakeApi
    attr_reader :sent
    def initialize; @sent = []; end
    def sendMessage(**kwargs); @sent << kwargs; OpenStruct.new(message_id: 1); end
  end
  FakeBot = Struct.new(:api)

  def setup
    super
    Settings.auth = { 'super_admin_uids' => [] }
    @bot = FakeBot.new(FakeApi.new)
  end

  def msg(chat_id:, type:, text: 'бот привет', title: 'Fun and nausea',
          first_name: nil, last_name: nil, username: nil, uid: 555)
    OpenStruct.new(
      from: OpenStruct.new(id: uid, username: username),
      text: text, caption: nil,
      chat: OpenStruct.new(id: chat_id, type: type, title: title,
                           first_name: first_name, last_name: last_name, username: username),
    )
  end

  def test_unauthorized_group_recorded_unauthorized_without_notifying
    refute Chat.where(chat_id: GROUP).exists?
    BotDispatcher.handle_message(@bot, msg(chat_id: GROUP, type: 'supergroup'))
    chat = Chat.find_by(chat_id: GROUP)
    refute_nil chat, 'unauthorized group must be recorded so it surfaces in /admin'
    refute chat.authorized, 'recorded group must stay unauthorized'
    assert_equal 'Fun and nausea', chat.title
    assert_equal 'supergroup', chat.chat_type
    assert_empty @bot.api.sent, 'groups must NOT notify admins'
  end

  def test_unauthorized_private_non_start_not_recorded
    BotDispatcher.handle_message(@bot, msg(chat_id: 777, type: 'private', text: 'привет',
                                           title: nil, first_name: 'Вася'))
    assert_nil Chat.find_by(chat_id: 777),
               'random unauthorized DMs must not pollute the chats table'
    assert_empty @bot.api.sent
  end

  # Recording an already-seen unauthorized group refreshes its metadata
  # (title/last_seen — so the menu's "dead rows sink" ordering stays fresh)
  # but must never touch `authorized` (touch_seen sets it only on new rows).
  # NB: the real guard against flipping an *authorized* chat is the enclosing
  # `unless authorized?` — such a chat never reaches this branch at all.
  def test_recording_refreshes_metadata_but_preserves_unauthorized_state
    Chat.create!(chat_id: GROUP, title: 'old', chat_type: 'supergroup', authorized: false, audio: false)
    BotDispatcher.handle_message(@bot, msg(chat_id: GROUP, type: 'supergroup'))
    row = Chat.find_by(chat_id: GROUP)
    refute row.authorized, 'recording must never flip auth state'
    assert_equal 'Fun and nausea', row.title, 'recording should refresh the title'
  end

  # End-to-end through handle_message: a private /start still files the access
  # request (row + admin notification) while the new non-private recording
  # branch stays skipped — locks in the ordering interaction from review #1.
  def test_private_start_files_request_and_skips_recording_branch
    admin = 9001
    Settings.auth = { 'super_admin_uids' => [admin] }
    BotDispatcher.handle_message(@bot, msg(chat_id: 777, type: 'private', text: '/start',
                                           title: nil, first_name: 'Вася', uid: 777))
    row = Chat.find_by(chat_id: 777)
    refute_nil row, 'private /start must still create the AccessRequest row'
    refute row.authorized, 'request must not auto-authorize'
    to_admin = @bot.api.sent.select { |m| m[:chat_id] == admin }
    to_user  = @bot.api.sent.select { |m| m[:chat_id] == 777 }
    assert_equal 1, to_admin.size, 'super-admin must be notified exactly once'
    assert_includes to_admin.first[:reply_markup].inline_keyboard.flatten.map(&:callback_data),
                    'adm:req_accept:777'
    assert_equal 1, to_user.size
    assert_includes to_user.first[:text], 'отправлена'
  end
end

# Reaction-count capture (S1). The per-user delta path is best-effort and
# lossy; message_reaction_count is authoritative and must OVERWRITE (not
# increment) so it provably reconciles drift.
class BotDispatcherReactionTest < BotTest
  GROUP = -1008888

  def setup
    super
    Chat.create!(chat_id: GROUP, title: 'g', chat_type: 'supergroup', authorized: true, audio: false)
    @msg = Message.create!(chat_id: GROUP, message_id: 42, role: 'user', body: 'смешно', user_uid: 7)
  end

  def reaction(chat_id: GROUP, message_id: 42, old: 0, new: 1, user: OpenStruct.new(id: 7))
    OpenStruct.new(chat: OpenStruct.new(id: chat_id), message_id: message_id,
                   old_reaction: Array.new(old) { OpenStruct.new },
                   new_reaction: Array.new(new) { OpenStruct.new }, user: user)
  end

  def count_update(chat_id: GROUP, message_id: 42, totals: [2])
    OpenStruct.new(chat: OpenStruct.new(id: chat_id), message_id: message_id,
                   reactions: totals.map { |t| OpenStruct.new(total_count: t) })
  end

  def test_delta_add_increments
    BotDispatcher.handle_reaction(reaction(old: 0, new: 1))
    BotDispatcher.handle_reaction(reaction(old: 1, new: 2))
    assert_equal 2, @msg.reload.reactions_count
  end

  def test_swap_is_zero_delta
    @msg.update!(reactions_count: 1)
    BotDispatcher.handle_reaction(reaction(old: 1, new: 1)) # 👍→❤️
    assert_equal 1, @msg.reload.reactions_count
  end

  def test_removal_clamps_at_zero
    @msg.update!(reactions_count: 1)
    BotDispatcher.handle_reaction(reaction(old: 2, new: 0))
    assert_equal 0, @msg.reload.reactions_count
  end

  def test_nil_user_tolerated
    BotDispatcher.handle_reaction(reaction(old: 0, new: 1, user: nil))
    assert_equal 1, @msg.reload.reactions_count
  end

  def test_count_update_overwrites_not_increments
    @msg.update!(reactions_count: 5) # deliberately drifted
    BotDispatcher.handle_reaction_count(count_update(totals: [1, 1]))
    assert_equal 2, @msg.reload.reactions_count, 'authoritative count must reconcile drift'
  end

  def test_unauthorized_chat_ignored
    other = Message.create!(chat_id: -1007777, message_id: 42, role: 'user', body: 'x', user_uid: 7)
    BotDispatcher.handle_reaction(reaction(chat_id: -1007777))
    BotDispatcher.handle_reaction_count(count_update(chat_id: -1007777, totals: [9]))
    assert_equal 0, other.reload.reactions_count
  end

  def test_unknown_message_is_noop
    BotDispatcher.handle_reaction(reaction(message_id: 777)) # no row — must not raise
    BotDispatcher.handle_reaction_count(count_update(message_id: 777))
    assert_equal 0, @msg.reload.reactions_count
  end
end

# A failing admin-menu callback used to escape bot.listen and restart the
# whole long-poll loop.
class BotDispatcherCallbackTest < BotTest
  def setup
    AdminMenu::CallbackHandler.singleton_class.send(:alias_method, :__handle_test, :handle)
    AdminMenu::CallbackHandler.define_singleton_method(:handle) { |*_| raise 'editMessageText failed' }
  end

  def teardown
    AdminMenu::CallbackHandler.singleton_class.send(:alias_method, :handle, :__handle_test)
    AdminMenu::CallbackHandler.singleton_class.send(:remove_method, :__handle_test)
  end

  def test_callback_handler_error_does_not_propagate
    raised = false
    AdminMenu::CallbackHandler.define_singleton_method(:handle) { |*_| raised = true; raise 'editMessageText failed' }
    query = OpenStruct.new(message: OpenStruct.new(chat: OpenStruct.new(id: 4242)))
    BotDispatcher.handle_callback(Object.new, query)
    assert raised, 'handler must actually have been called'
    event = BackgroundTask.where(task_type: 'agent_event', chat_id: 4242).last
    refute_nil event
    assert_equal 'runtime_error', event.params_hash['event_type']
    assert_includes event.params_hash['summary'], 'bot_dispatcher.callback'
  end
end
