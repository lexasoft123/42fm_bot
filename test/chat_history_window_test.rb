require_relative 'test_helper'
require_relative '../lib/chat_history_window'

class ChatHistoryWindowTest < BotTest
  def row(id, text, time, chat: 12, topic: nil, role: 'user', reply: nil)
    Message.create!(chat_id: chat, message_id: id, message_thread_id: topic, role: role,
      body: text, created_at: time, reply_to_message_id: reply)
  end

  def answer(text, origin:, forum: false, topic: nil, reply: nil)
    ChatHistoryWindow.answer(text: text, chat_id: 12, origin: origin, forum_chat: forum,
      thread_id: topic, reply_id: reply)
  end

  def test_exact_last_300_excludes_request_future_and_other_chats
    t = Time.utc(2026, 12, 6)
    row(1, 'эхо', t)
    300.times { |i| row(2+i, i.even? ? 'Эхо, эхо! эхоход' : '[Медиа]', t, topic: i % 2, role: i % 5 == 0 ? 'bot' : 'user') }
    row(302, 'эхо', t, chat: 99)
    row(303, 'эхо', t)
    row(304, 'эхо', t)
    result = answer('Сколько раз встречается слово «эхо» в последних 300 сообщениях?', origin: 303)
    assert_includes result, '— 300, в сообщениях — 150'
    assert_includes result, 'Проверено 300 из 300'
  end

  def test_counts_only_the_requested_topic_and_discloses_dictionary
    t = Time.utc(2026, 12, 6)
    row(1, 'хлеб, страхуем, рубля, учёба', t)
    row(2, 'Пиздец! Хуй. Блядь.', t)
    row(3, 'Хуй!', t, topic: 8)
    row(4, 'request', t)
    result = answer('Посчитай количество ругательств в последних 300 сообщениях', origin: 4, forum: true)
    assert_includes result, '— 3, в сообщениях — 1'
    assert_includes result, 'Проверено 2 из 300'
    assert_includes result, 'маскировки не учтены'
  end

  def test_anniversary_uses_moscow_day_and_verified_recap_parent
    row(1, 'вне интервала', Time.utc(2024, 2, 27, 20, 59))
    row(2, 'Вечерний фестиваль', Time.utc(2024, 2, 27, 21))
    row(3, 'Праздничный концерт', Time.utc(2024, 2, 28, 20, 59))
    row(4, 'После полуночи', Time.utc(2024, 2, 28, 21))
    t = Time.utc(2025, 2, 27, 23)
    row(10, 'Что тут происходит?', t)
    row(11, 'Сводка', t, role: 'bot', reply: 10)
    row(12, 'А год назад?', t)
    result = answer('А год назад?', origin: 12, reply: 11)
    assert_includes result, '28.02.2024 по Москве, сообщений: 2'
    assert_includes result, 'Вечерний фестиваль'
    assert_includes result, 'Праздничный концерт'
    refute_includes result, 'После полуночи'
    assert_nil answer('А год назад?', origin: 12, reply: 99)
    assert_nil answer('Когда я ездил в Париж год назад?', origin: 12, reply: 11)
  end

  def test_informal_recap_with_an_open_ended_count_reports_the_window_actually_read
    t = Time.utc(2026, 12, 6)
    row(40, 'Обсуждали плейлист.', t)
    row(41, 'запрос', t)
    result = answer('Что тут нафлудили в последних 200+ сообщениях?', origin: 41)
    assert_includes answer('бот че тут нафлудили на 300 сообщений?', origin: 41), 'Проверено 1 из 300'
    assert_includes result, 'Проверено 1 из 200'
    assert_includes result, 'плейлист'
  end

  def test_partial_and_empty_recap_coverage_is_explicit
    t = Time.utc(2026, 12, 6)
    row(42, 'запрос', t)
    assert_includes answer('Резюме последних 300 сообщений', origin: 42), 'нет сохранённых сообщений'
    row(41, '[Фото]', t-1, topic: 8)
    row(43, 'запрос', t, topic: 8)
    result = answer('Резюме последних 300 сообщений', origin: 43, forum: true, topic: 8)
    assert_includes result, '1 из 300'
    assert_includes result, 'нет содержательного'
    assert_nil answer('Кто написал последние 300 сообщений?', origin: 42)
  end
end
