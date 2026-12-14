require_relative 'test_helper'
require 'ostruct'
require 'telegram/bot'
require 'yaml'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

# reply_to_bot? reads the bot id off the token; define a stub before
# gpt_chat is exercised (each test file runs in its own process).
unless Settings.respond_to?(:telegram)
  Settings.singleton_class.send(:define_method, :telegram) { { 'token' => '4242:FAKE' } }
end

require_relative '../lib/command_result'
require_relative '../lib/command_context'
require_relative '../lib/commands/base'
require_relative '../lib/commands/gpt_helpers'
require_relative '../lib/commands/gpt_chat'

# Registry-level dispatch coverage needs every command class loaded.
%w[admin_menu_open tts_voice bober_voice order_block order_request
   radio_search radio_track stats radio_queue weather listeners
   remove_track remaining history radio_top meta help knowledge_add
   knowledge_list knowledge_delete knowledge_review knowledge_restore news rules quote
   wrapped dice phrase_top task_cancel task_queue cost_report fallback_reply
   registry].each { |f| require_relative "../lib/commands/#{f}" }

# Fake agent runner so execute() never talks to an LLM. Safe to define:
# this file never requires the real lib/agent/runner.
module Agent
  class Runner
    class << self
      attr_accessor :last_kwargs
    end

    def initialize(**kwargs)
      self.class.last_kwargs = kwargs
    end

    def run = 'ok'
    def deferred_recall_receipt = nil
  end
end

# Prefix-less interaction in private chats: bare DM text routes to the
# agent; groups still require a prefix (or reply-to-bot).
class GptChatMatchTest < BotTest
  FakeUser = Struct.new(:uid, :name, :role) do
    def super_admin? = false
  end

  def fake_user
    FakeUser.new(5, 'vasya', 'member')
  end

  def msg(text, type:, reply_to: nil)
    OpenStruct.new(
      text: text, message_id: 100, reply_to_message: reply_to,
      photo: nil, message_thread_id: nil, from: OpenStruct.new(id: 1),
      chat: OpenStruct.new(type: type)
    )
  end

  def ctx_for(text, type: 'supergroup', user: fake_user, reply_to: nil)
    CommandContext.new(
      bot: nil, message: msg(text, type: type, reply_to: reply_to),
      user: user, chat_id: -100123, radio: nil, reply_master: nil,
      cmd: text.downcase
    )
  end

  def gpt(ctx) = Commands::GptChat.new(ctx)

  def test_video_reference_context_uses_only_the_current_chat_and_topic
    ctx = ctx_for('бот сделай ролик')
    message = ctx.message
    message.chat.id = ctx.chat_id
    message.message_thread_id = 70
    reply = msg(nil, type: 'supergroup')
    reply.chat.id = ctx.chat_id
    reply.message_id = 81
    reply.message_thread_id = 70
    reply.video = OpenStruct.new(file_id: 'clip-81', file_size: 600)
    message.reply_to_message = reply

    refs = -> { gpt(ctx).send(:video_references, nil, nil, forum_chat: true) }
    assert_equal({ 81 => { video_file_id: 'clip-81', video_file_size: 600 } }, refs.call)
    reply.message_thread_id = 71
    assert_empty refs.call
    reply.message_thread_id = 70
    reply.chat.id = -100124
    assert_empty refs.call
  end

  # --- match? ---

  def test_private_bare_text_matches
    assert gpt(ctx_for('привет, как дела?', type: 'private')).match?
  end

  def test_group_bare_text_does_not_match
    refute gpt(ctx_for('привет, как дела?')).match?
  end

  def test_private_slash_command_does_not_match
    refute gpt(ctx_for('/start', type: 'private')).match?
    refute gpt(ctx_for('/unknown_cmd', type: 'private')).match?
  end

  def test_prefixed_still_matches_everywhere
    assert gpt(ctx_for('бот привет', type: 'private')).match?
    assert gpt(ctx_for('бот привет')).match?
  end

  def test_reply_to_bot_still_matches_in_group
    bot_id = Settings.telegram['token'].split(':').first.to_i
    reply = OpenStruct.new(from: OpenStruct.new(id: bot_id), photo: nil)
    assert gpt(ctx_for('а подробнее?', reply_to: reply)).match?
  end

  # --- registry: which command actually wins ---

  def winner(ctx)
    Commands::REGISTRY.find { |klass| klass.new(ctx).match? }
  end

  def test_addressed_go_ahead_on_another_users_song_brief_dispatches_to_agent
    target = OpenStruct.new(from: OpenStruct.new(id: 12), text: 'Бот сделай трек про весну', message_id: 80)
    assert_equal Commands::GptChat, winner(ctx_for('Бот ебашь', reply_to: target))
  end

  def test_explicit_summons_and_prefixed_followups_dispatch_to_gpt_chat
    ['Бот?', '!бот?', '!бот, а подробнее?', 'Бот:подскажи'].each do |text|
      ctx = ctx_for(text)
      assert_equal Commands::GptChat, winner(ctx), text
      assert Commands::GptChat.addressed?(ctx.message), text
    end
  end

  def test_bot_word_in_ordinary_chatter_does_not_address_the_bot
    ['в чате какой-то бот?', 'боты опять шумят', 'ботаник'].each do |text|
      assert_equal Commands::FallbackReply, winner(ctx_for(text)), text
    end
  end

  def test_bare_private_text_dispatches_to_gpt_chat
    assert_equal Commands::GptChat, winner(ctx_for('как дела', type: 'private'))
  end

  def test_bober_easter_egg_still_wins_in_private
    # Deliberate: unprefixed Easter eggs above GptChat keep priority in DMs.
    # BoberVoice is unanchored — matches mid-sentence.
    assert_equal Commands::BoberVoice,
                 winner(ctx_for('у меня дома бобёр живёт', type: 'private'))
  end

  def test_tts_easter_egg_still_wins_in_private
    # TtsVoice is start-anchored but unprefixed — bare «ублюдки …» wins.
    assert_equal Commands::TtsVoice,
                 winner(ctx_for('ублюдки привет ребята', type: 'private'))
  end

  def test_bare_group_text_falls_to_fallback_reply
    assert_equal Commands::FallbackReply, winner(ctx_for('просто текст'))
  end

  def test_prefixed_command_keeps_priority_in_private
    assert_equal Commands::Rules, winner(ctx_for('бот правила', type: 'private'))
  end
end

# execute(): prefix stripping + phrase harvesting stays prefix-gated.
class GptChatExecuteTest < BotTest
  def setup
    super
    Agent::Runner.last_kwargs = nil
    @user = User.create!(uid: 7, name: 'kat', first_name: 'Катя', role: 'member')
  end

  def msg(text, type:)
    OpenStruct.new(
      text: text, message_id: 100, reply_to_message: nil,
      photo: nil, message_thread_id: nil, from: OpenStruct.new(id: 1),
      chat: OpenStruct.new(id: -100123, type: type)
    )
  end

  def command(text, type: 'private', bot: nil, message: nil)
    ctx = CommandContext.new(
      bot: bot, message: message || msg(text, type: type), user: @user,
      chat_id: -100123, radio: nil, reply_master: nil, cmd: text.downcase
    )
    c = Commands::GptChat.new(ctx)
    # Keep execute() off the network/heavy paths; phrase + runner are real.
    c.define_singleton_method(:get_chat_context) { [] }
    c.define_singleton_method(:get_relevant_knowledge) { |_q| nil }
    c.define_singleton_method(:attached_audio) { nil }
    c
  end

  def test_summon_gets_a_reply_without_starting_an_agent_turn
    PendingAudioRequest.register(chat_id: -100123, uid: @user.uid, text: 'сделай кавер', message_id: 1, tool: 'cover_audio')
    result = command('!Бот?!', type: 'supergroup').execute
    assert_nil PendingAudioRequest.take(-100123, @user.uid)

    assert_equal 'Я здесь. Чем помочь?', result.payload
    assert_equal 100, result.meta[:reply_to_message_id]
    assert_nil Agent::Runner.last_kwargs
  end

  def test_punctuated_bot_prefix_preserves_the_original_followup
    assert_equal 'ok', command('!Бот, А что с Эфиром?', type: 'supergroup').execute.payload
    assert_equal 'А что с Эфиром?', Agent::Runner.last_kwargs[:text]
    assert_equal '!Бот, А что с Эфиром?', Agent::Runner.last_kwargs[:original_request_text]
  end

  def test_sticker_only_uses_original_static_sticker_without_exposing_a_photo_source
    source = msg(nil, type: 'private')
    source.sticker = OpenStruct.new(file_id: 'static-webp', is_animated: false, is_video: false,
                                    thumbnail: OpenStruct.new(file_id: 'smaller-thumb'))
    pixels = { data: 'dm9jYWw=', media_type: 'image/webp' }
    fetch = lambda do |_api, file_id, chat_id:|
      assert_equal 'static-webp', file_id
      assert_equal -100123, chat_id
      pixels
    end

    TelegramFile.stub(:download_visual_preview, fetch) do
      assert_equal 'ok', command(TelegramVisualAttachment::DEFAULT_PROMPT, message: source).execute.payload
    end

    args = Agent::Runner.last_kwargs
    assert_equal TelegramVisualAttachment::DEFAULT_PROMPT, args[:text]
    assert_equal pixels.merge(kind: :sticker, thumbnail: false), args[:visual_preview]
    assert_nil args[:image]
    refute args[:photo_source_present]
  end

  def test_reply_to_a_gif_uses_only_its_thumbnail_in_the_same_forum_topic
    source = msg('бот что здесь?', type: 'supergroup')
    source.chat.is_forum = true
    source.message_thread_id = 5
    source.reply_to_message = OpenStruct.new(
      message_id: 99, chat: source.chat, message_thread_id: 5,
      animation: OpenStruct.new(file_id: 'animation-mp4', thumbnail: OpenStruct.new(file_id: 'gif-frame'))
    )
    pixels = { data: 'dm9jYWw=', media_type: 'image/jpeg' }
    fetch = lambda do |_api, file_id, chat_id:|
      assert_equal 'gif-frame', file_id
      assert_equal -100123, chat_id
      pixels
    end

    TelegramFile.stub(:download_visual_preview, fetch) do
      assert_equal 'ok', command(source.text, message: source).execute.payload
    end
    assert_equal pixels.merge(kind: :animation, thumbnail: true), Agent::Runner.last_kwargs[:visual_preview]
    refute Agent::Runner.last_kwargs[:photo_source_present]

    source.reply_to_message.message_thread_id = 6
    TelegramFile.stub(:download_visual_preview, ->(*) { flunk 'downloaded a preview from another topic' }) do
      command(source.text, message: source).execute
    end
    assert_nil Agent::Runner.last_kwargs[:visual_preview]
  end

  def test_animated_sticker_without_a_thumbnail_has_a_visible_fallback
    source = msg(nil, type: 'private')
    source.sticker = OpenStruct.new(file_id: 'sticker-tgs', is_animated: true, is_video: false)

    TelegramFile.stub(:download_visual_preview, ->(*) { flunk 'downloaded the full animation' }) do
      result = command(TelegramVisualAttachment::DEFAULT_PROMPT, message: source).execute
      assert_equal TelegramVisualAttachment::UNAVAILABLE_REPLY, result.payload
    end

    assert_nil Agent::Runner.last_kwargs
  end

  def test_wordplay_questions_deliver_the_agent_answer
    answer = 'Да. Слово «топот» одинаково читается в обе стороны.'
    runner = Object.new
    runner.define_singleton_method(:run) { answer }
    runner.define_singleton_method(:deferred_recall_receipt) { nil }
    Agent::Runner.stub(:new, runner) do
      assert_equal answer, command('бот «Топот» — это палиндром?', type: 'supergroup').execute.payload
    end
  end

  def test_queued_recall_leaves_delivery_to_the_worker
    runner = Struct.new(:run, :deferred_recall_receipt).new('Ищу.', 'Ищу.')
    Agent::Runner.stub(:new, runner) do
      assert_equal :none, command('бот Кто тогда вёл эфир?').execute.type
    end
  end

  def test_private_chat_starts_a_thinking_draft_and_passes_the_verified_answer_to_delivery
    drafts = []
    api = Object.new
    api.define_singleton_method(:send_message_draft) { |**payload| drafts << payload; true }
    api.define_singleton_method(:send_rich_message_draft) do |**payload|
      drafts << payload
      true
    end
    expected = [{ chat_id: -100123, draft_id: 100,
                  rich_message: { blocks: [{ type: 'thinking', text: 'Думаю…' }], skip_entity_detection: true } }]
    runner_factory = lambda do |progress:, **|
      assert_equal expected, drafts
      runner = Object.new
      runner.define_singleton_method(:run) do
        progress.call(:thinking)
        'Ответ из Runner'
      end
      runner.define_singleton_method(:deferred_recall_receipt) { nil }
      runner
    end
    settings = Settings.telegram.merge('rich_messages' => true, 'reply_streaming' => true)
    Settings.stub(:telegram, settings) do
      Agent::Runner.stub(:new, runner_factory) do
        result = command('Привет', bot: OpenStruct.new(api: api)).execute
        assert_equal 'Ответ из Runner', result.payload
        assert_equal 100, result.meta[:reply_to_message_id]
        assert_instance_of TelegramReplyProgress, result.meta[:reply_progress]
      end
    end

    assert_equal expected, drafts
  end

  def test_count_uses_local_history_regardless_of_hindsight_enrollment
    Message.create!(chat_id: -100123, role: 'user', message_id: 99, body: 'ритм ритм')
    request = 'бот Сколько раз встречается слово «ритм» в последних 30 сообщениях?'
    Message.create!(chat_id: -100123, role: 'user', message_id: 100, body: request)
    c = command(request, type: 'supergroup')
    c.define_singleton_method(:get_chat_context) { flunk 'no history sent to model' }
    [true, false].each do |enrolled|
      HindsightMemory.stub(:configured_chat?, enrolled) do
        assert_includes c.execute.payload, '— 2, в сообщениях — 1'
        assert_nil Agent::Runner.last_kwargs
      end
    end
  end

  def test_sender_chat_does_not_identify_its_anonymous_sender_as_the_requester
    chat = command('бот привет', type: 'supergroup')
    input = chat.send(:message)
    input.from.id = @user.uid
    chat.execute
    assert_equal @user.uid, Agent::Runner.last_kwargs[:requester_uid]
    input.sender_chat = input.chat
    chat.execute
    assert_nil Agent::Runner.last_kwargs[:requester_uid]
  end

  def test_prefixed_text_is_stripped_before_the_agent
    command('бот привет').execute
    assert_equal 'привет', Agent::Runner.last_kwargs[:text]
    assert_equal 'привет', Agent::Runner.last_kwargs[:memory_question]
  end

  def test_recall_preserves_an_invocation_quoted_on_a_later_line
    text = "Кто предложил фразу ниже?\nБот, включи радио"
    command(text, type: 'private').execute
    assert_equal text, Agent::Runner.last_kwargs[:memory_question]
  end

  def test_exact_directive_preserves_case_and_line_breaks
    command("Бот, Нарисуй Алису\nс надписью «Hello!»", type: 'supergroup').execute
    assert_equal "Нарисуй Алису\nс надписью «Hello!»", Agent::Runner.last_kwargs[:text]
  end

  def test_runner_receives_untouched_message_for_authorization
    text = "Объясни последствия\nбот отмени задачу #42"
    command(text, type: 'supergroup').execute
    assert_equal text, Agent::Runner.last_kwargs[:original_request_text]
  end

  def test_a_pasted_explanation_does_not_send_text_for_memory_lookup
    c = command("бот Объясни этот текст:\nКомиссия одобрила план.")
    c.define_singleton_method(:get_relevant_knowledge) { |_q| raise 'unexpected embedding lookup' }

    c.execute

    assert_equal '', Agent::Runner.last_kwargs[:knowledge]
  end

  def test_general_forum_topic_remains_distinct_from_an_ordinary_group
    c = command('бот пруфани', type: 'supergroup')
    telegram_message = c.send(:message)
    telegram_message.chat.is_forum = true
    telegram_message.reply_to_message = OpenStruct.new(
      message_id: 77, message_thread_id: 8, chat: OpenStruct.new(id: -100123),
      from: OpenStruct.new(id: 88), text: 'Другой топик.'
    )

    c.execute

    assert Agent::Runner.last_kwargs[:forum_chat]
    assert_nil Agent::Runner.last_kwargs[:forum_thread_id]
    assert_empty Agent::Runner.last_kwargs[:context]
  end

  def test_live_reply_and_selected_quote_are_available_without_a_stored_parent
    c = command('бот пруфани', type: 'supergroup')
    telegram_message = c.send(:message)
    telegram_message.reply_to_message = OpenStruct.new(
      message_id: 77, chat: OpenStruct.new(id: -100123), from: OpenStruct.new(id: 88),
      text: 'Введение с другой темой. Выбранное утверждение.',
      forward_origin: OpenStruct.new(type: 'hidden_user')
    )
    telegram_message.quote = OpenStruct.new(text: 'Выбранное утверждение.')
    c.define_singleton_method(:get_relevant_knowledge) { |_q| raise 'proof follow-ups do not need RAG' }

    c.execute

    source = JSON.parse(Agent::Runner.last_kwargs[:context]).find { |row| row['id'] == 77 }
    assert_equal 'Выбранное утверждение.', source['quote']
    assert_equal 'Введение с другой темой. Выбранное утверждение.', source['msg']
    assert source['fwd']
    assert_equal 88, source.dig('who', 'uid')
    assert_equal '', Agent::Runner.last_kwargs[:knowledge]
  end

  def test_hindsight_defers_search_and_supplies_selected_quote_and_reply_author_to_agent
    c = command('бот А когда это было?', type: 'supergroup')
    telegram_message = c.send(:message)
    telegram_message.reply_to_message = OpenStruct.new(
      message_id: 77, chat: OpenStruct.new(id: -100123), from: OpenStruct.new(id: 88, username: 'mirafm'),
      text: 'Текст про разные эфиры. Первый ночной эфир на Маяке.'
    )
    telegram_message.quote = OpenStruct.new(text: 'Первый ночной эфир на Маяке.')
    c.define_singleton_method(:get_relevant_knowledge) { |*| raise 'unexpected automatic lookup' }
    HindsightMemory.stub(:fact_search?, true) { c.execute }

    assert_equal '', Agent::Runner.last_kwargs[:knowledge]
    row = JSON.parse(Agent::Runner.last_kwargs[:context]).find { |r| r['id'] == 77 }
    assert_equal 'mirafm', row.dig('who', 'username')
    assert_equal 'Первый ночной эфир на Маяке.', row['quote']
    assert_equal 'А когда это было?', Agent::Runner.last_kwargs[:text]
  end

  def test_selected_rich_quote_reaches_the_agent_when_plain_text_is_empty
    c = command('Что тут имеется в виду?')
    telegram_message = c.send(:message)
    telegram_message.reply_to_message = Telegram::Bot::Types::Message.new(
      message_id: 77, date: 0, chat: { id: -100123, type: 'private' },
      rich_message: { blocks: [{ type: 'paragraph', text: 'Текст исходного ответа.' }] }
    )
    telegram_message.quote = Telegram::Bot::Types::TextQuote.new(
      text: '', position: 0, is_manual: true,
      rich_texts: [
        'Вариант ', { type: 'bold', text: ['для ', { type: 'italic', text: 'эфира' }] },
        ' ', { type: 'custom_emoji', custom_emoji_id: '1', alternative_text: '🎵' },
        ' и формула ', { type: 'mathematical_expression', expression: 'x^2' }
      ]
    )

    c.execute

    kwargs = Agent::Runner.last_kwargs
    source = JSON.parse(kwargs.fetch(:context)).find { |row| row['id'] == 77 }
    assert_equal 'Вариант для эфира 🎵 и формула x^2', source.fetch('quote')
    assert_equal 'Что тут имеется в виду?', kwargs.fetch(:memory_question)
    assert_equal 77, kwargs.fetch(:reply_to_message_id)
  end

  def test_reply_to_a_completed_preview_uses_that_messages_final_body
    c = command('А почему?', type: 'supergroup')
    input = c.send(:message)
    input.reply_to_message = OpenStruct.new(
      message_id: 77, chat: input.chat, from: OpenStruct.new(id: 4242), text: '🔎 Ищу в интернете…'
    )
    Message.create!(chat_id: -100123, message_id: 77, role: 'bot', reply_to_message_id: 65, body: 'Текст готового ответа.')
    Message.create!(chat_id: -100123, message_id: 78, role: 'bot', reply_to_message_id: 65, body: 'Картинка в очереди.')

    c.execute

    source = JSON.parse(Agent::Runner.last_kwargs.fetch(:context)).find { |row| row['id'] == 77 }
    assert_equal 'Текст готового ответа.', source.fetch('msg')
  end

  def test_reply_to_a_bot_media_caption_keeps_the_live_caption
    c = command('А почему?', type: 'supergroup')
    input = c.send(:message)
    input.reply_to_message = OpenStruct.new(
      message_id: 77, chat: input.chat, from: OpenStruct.new(id: 4242), caption: 'Сохранил трек в WAV.'
    )
    Message.create!(chat_id: -100123, message_id: 77, role: 'bot', body: '[wav: Радио]')

    c.execute

    source = JSON.parse(Agent::Runner.last_kwargs.fetch(:context)).find { |row| row['id'] == 77 }
    assert_equal 'Сохранил трек в WAV.', source.fetch('msg')
  end

  def test_live_reply_keeps_all_4096_characters_without_a_stored_parent
    c = command('бот переведи это сообщение', type: 'supergroup')
    telegram_message = c.send(:message)
    final_sentence = 'Последняя строка тоже нужна.'
    body = 'а' * (4_096 - final_sentence.length) + final_sentence
    telegram_message.reply_to_message = OpenStruct.new(
      message_id: 77, chat: OpenStruct.new(id: -100123), from: OpenStruct.new(id: 88), text: body
    )
    telegram_message.quote = OpenStruct.new(text: body[-1_024, 1_024])

    c.execute

    source = JSON.parse(Agent::Runner.last_kwargs[:context]).find { |row| row['id'] == 77 }
    assert_equal body, source['msg']
    assert_equal body[-1_024, 1_024], source['quote']
  end

  def test_short_live_reply_keeps_the_stored_3500_character_body
    c = command('бот переведи это сообщение', type: 'supergroup')
    telegram_message = c.send(:message)
    final_sentence = 'Отдельное заключительное предложение.'
    body = 'а' * (3_500 - final_sentence.length) + final_sentence
    stored = Message.create!(chat_id: -100123, role: 'user', message_id: 77, body: body)
    c.define_singleton_method(:get_chat_context) { JSON.generate([ChatContext.serialize_msg(stored)]) }
    telegram_message.reply_to_message = OpenStruct.new(
      message_id: 77, chat: OpenStruct.new(id: -100123), from: OpenStruct.new(id: 88), text: body[0, 3_000]
    )

    c.execute

    source = JSON.parse(Agent::Runner.last_kwargs[:context]).find { |row| row['id'] == 77 }
    assert_equal body, source['msg']
    refute source.key?('quote')
  end

  def test_native_followup_recovers_implicit_subject_through_text_replies_only_in_this_topic
    chat = -100123
    Message.create!(chat_id: chat, message_id: 65, message_thread_id: 1, body: 'Соседняя тема')
    Message.create!(chat_id: chat, message_id: 66, message_thread_id: 2, reply_to_message_id: 65, body: 'Лада вела эфир на Маяке')
    Message.create!(chat_id: chat, message_id: 67, message_thread_id: 2, reply_to_message_id: 66, body: 'Это был её дебют?')
    Message.create!(chat_id: chat, message_id: 68, message_thread_id: 2, reply_to_message_id: 67, body: 'Да')
    Message.create!(chat_id: -200, message_id: 66, message_thread_id: 2, body: 'Другой чат')
    c = command('бот А когда это было?', type: 'supergroup')
    m = c.send(:message)
    m.chat.is_forum = true
    m.message_thread_id = 2
    m.reply_to_message = OpenStruct.new(message_id: 68, message_thread_id: 2, text: 'Да', from: OpenStruct.new(id: 50))
    HindsightMemory.stub(:fact_search?, true) { c.execute }
    rows = JSON.parse(Agent::Runner.last_kwargs[:context])
    assert_equal [66, 67, 68], rows.map { |r| r['id'] }
    assert_equal 'Лада вела эфир на Маяке', rows.first['msg']
    assert_equal 67, rows.last['reply_to']
  end

  def test_native_chain_keeps_the_subject_before_the_nearest_linked_photo
    Message.create!(chat_id: -100123, role: 'user', message_id: 70, body: 'Лада, эфир на Маяке')
    Message.create!(chat_id: -100123, role: 'user', message_id: 71, reply_to_message_id: 70, attachment_photo_file_id: 'photo')
    Message.create!(chat_id: -100123, role: 'bot', message_id: 72, reply_to_message_id: 71, body: 'Студия')
    c = command('бот А когда это было?', type: 'supergroup')
    bot_id = Settings.telegram['token'].split(':').first.to_i
    c.send(:message).reply_to_message = OpenStruct.new(message_id: 72, from: OpenStruct.new(id: bot_id), text: 'Студия')
    HindsightMemory.stub(:fact_search?, true) { c.execute }
    rows = JSON.parse(Agent::Runner.last_kwargs[:context])
    assert_equal [70, 71, 72], rows.map { |r| r['id'] }
    assert_equal 71, rows.last['linked_photo_id']
  end

  def test_text_followup_preserves_original_photo_without_preloading_pixels
    chat_id = -100123
    Message.create!(chat_id: chat_id, role: 'user', message_id: 71, attachment_photo_file_id: 'photo')
    Message.create!(chat_id: chat_id, role: 'user', message_id: 72, reply_to_message_id: 71, body: 'Что здесь написано?')
    Message.create!(chat_id: chat_id, role: 'bot', message_id: 73, reply_to_message_id: 72, body: 'Это каламбур.')
    Message.create!(chat_id: chat_id, role: 'user', message_id: 74, reply_to_message_id: 73, body: 'А в оригинале?')
    Message.create!(chat_id: chat_id, role: 'bot', message_id: 75, reply_to_message_id: 74, body: 'Вот перевод фразы.')
    c = command('А сами знаки что значат?', type: 'supergroup')
    bot_id = Settings.telegram['token'].split(':').first.to_i
    c.send(:message).reply_to_message = OpenStruct.new(message_id: 75, from: OpenStruct.new(id: bot_id),
      text: 'Вот перевод фразы.')
    c.define_singleton_method(:download_photo) { |*| raise 'should only load pixels on demand' }

    c.execute

    kwargs = Agent::Runner.last_kwargs
    rows = JSON.parse(kwargs.fetch(:context))
    assert_equal 'А сами знаки что значат?', kwargs.fetch(:text)
    assert_equal 71, rows.find { |row| row['id'] == 75 }.fetch('linked_photo_id')
    assert_equal [71, 72, 73, 74, 75], rows.map { |row| row.fetch('id') }
    assert_equal true, rows.first.fetch('photo')
    refute_includes kwargs.fetch(:context), 'attachment_photo_file_id'
    assert_nil kwargs.fetch(:image)
  end

  def test_linked_photo_lookup_cannot_cross_forum_topics
    chat_id = -100123
    Message.create!(chat_id: chat_id, role: 'user', message_id: 71, message_thread_id: 2,
      attachment_photo_file_id: 'unrelated-photo')
    Message.create!(chat_id: chat_id, role: 'bot', message_id: 75, message_thread_id: 3, reply_to_message_id: 71)
    c = command('А сами знаки?', type: 'supergroup')
    bot_id = Settings.telegram['token'].split(':').first.to_i
    message = c.send(:message)
    message.chat.is_forum = true
    message.message_thread_id = 3
    message.reply_to_message = OpenStruct.new(message_id: 75, message_thread_id: 3, from: OpenStruct.new(id: bot_id))

    c.execute

    rows = JSON.parse(Agent::Runner.last_kwargs.fetch(:context))
    assert_equal [75], rows.map { |row| row.fetch('id') }
    refute rows.first.key?('linked_photo_id')
  end

  def test_photo_download_failure_retains_source_identity
    c = command('Бот Что на фото?', type: 'supergroup')
    c.send(:message).photo = [OpenStruct.new(file_id: 'photo')]
    c.define_singleton_method(:download_photo) { |_id| nil }
    c.execute
    assert Agent::Runner.last_kwargs[:photo_source_present]
    assert_equal 100, Agent::Runner.last_kwargs[:photo_source_message_id]
    assert_nil Agent::Runner.last_kwargs[:image]
  end

  def test_reply_to_bot_image_document_uses_the_persisted_image_source
    c = command('бот поменяй фон', type: 'supergroup')
    bot_id = Settings.telegram['token'].split(':').first.to_i
    reply = OpenStruct.new(message_id: 77, from: OpenStruct.new(id: bot_id),
                           document: OpenStruct.new(file_id: 'generated-file'))
    c.send(:message).reply_to_message = reply
    Message.create!(chat_id: -100123, role: 'bot', message_id: 77, attachment_photo_file_id: 'generated-file')
    c.define_singleton_method(:download_photo) { |file_id| { data: file_id, media_type: 'image/png' } }

    c.execute
    assert_equal 77, Agent::Runner.last_kwargs[:photo_source_message_id]
    assert_equal 'generated-file', Agent::Runner.last_kwargs.dig(:image, :data)

    reply.document.file_id = 'unrelated-file'
    c.execute
    refute Agent::Runner.last_kwargs[:photo_source_present]
  end

  # A new request cancels a pending "send the audio next" follow-up, so a
  # track shared after an unrelated question doesn't replay an old request.
  def test_new_request_clears_pending_audio_followup
    PendingAudioRequest.register(chat_id: -100123, uid: @user.uid, text: 'сделай кавер', message_id: 1, tool: 'cover_audio')
    command('бот погода').execute
    assert_nil PendingAudioRequest.take(-100123, @user.uid)
  ensure
    PendingAudioRequest.reset!
  end

  def test_private_chat_flag_reaches_runner
    command('привет', type: 'private').execute
    assert_equal true, Agent::Runner.last_kwargs[:private_chat]
    command('бот привет', type: 'supergroup').execute
    assert_equal false, Agent::Runner.last_kwargs[:private_chat]
  end

  def test_bare_private_text_goes_to_agent_verbatim
    command('привет').execute
    assert_equal 'привет', Agent::Runner.last_kwargs[:text]
  end

  def test_bare_private_ty_text_is_not_harvested_as_phrase
    command('ты молодец').execute
    assert_equal 0, Phrase.count, 'DM small talk must not feed the Phrase collection'
  end

  def test_prefixed_ty_text_still_feeds_phrase_collection
    command('бот ты молодец').execute
    assert_equal 1, Phrase.count
    assert_equal 'молодец', Phrase.last.content
  end
end

# MessageResponder asks GptChat.addressed? when an error fires before dispatch
# (no CommandContext yet) — it must agree with #match?.
class GptChatAddressedTest < Minitest::Test
  def msg(text, type: 'supergroup', caption: nil, reply_from: nil)
    OpenStruct.new(
      text: text, caption: caption,
      chat: OpenStruct.new(id: 1, type: type),
      reply_to_message: (reply_from ? OpenStruct.new(from: OpenStruct.new(id: reply_from)) : nil)
    )
  end

  def test_prefixed_group_message_is_addressed
    assert Commands::GptChat.addressed?(msg('Бот, как дела'))
  end

  def test_plain_group_chatter_is_not_addressed
    refute Commands::GptChat.addressed?(msg('всем привет'))
  end

  def test_caption_prefix_is_addressed
    assert Commands::GptChat.addressed?(msg(nil, caption: 'бот что это'))
  end

  def test_private_text_is_addressed_but_slash_command_is_not
    assert Commands::GptChat.addressed?(msg('привет', type: 'private'))
    refute Commands::GptChat.addressed?(msg('/unknown', type: 'private'))
  end

  def test_reply_to_bot_is_addressed_reply_to_human_is_not
    assert Commands::GptChat.addressed?(msg('ага', reply_from: 4242))
    refute Commands::GptChat.addressed?(msg('ага', reply_from: 7))
  end

  def test_group_reply_can_address_someone_else_about_the_bot
    m = msg('@moderator верни прежний рисунок', reply_from: 4242)
    m.reply_to_message.from.username = 'radio_bot'
    refute Commands::GptChat.addressed?(m)
    m.text = '@radio_bot попробуй ещё раз'
    assert Commands::GptChat.addressed?(m)
  end

  def test_addressed_agrees_with_match
    [msg('Бот, как дела'), msg('всем привет'), msg('привет', type: 'private'), msg('/unknown', type: 'private'),
     msg('ага', reply_from: 4242), msg('ага', reply_from: 7), msg('жпт скажи'), msg('. точка')].each do |m|
      ctx = CommandContext.new(bot: nil, message: m, user: nil, chat_id: 1, radio: nil, reply_master: nil,
                               cmd: UnicodeUtils.downcase(m.text))
      assert_equal !!Commands::GptChat.new(ctx).match?, !!Commands::GptChat.addressed?(m), m.text
    end
  end
end
