require 'minitest/autorun'
require_relative '../lib/palindrome_check'
class PalindromeCheckTest < Minitest::Test
  def test_literal_questions
    assert_match(/\AДа/, PalindromeCheck.answer('«А роза упала на лапу Азора» — это палиндром?'))
    assert_match(/«акер»/, PalindromeCheck.answer('Проверь, палиндром ли «река»?'))
    assert_match(/\AНет/, PalindromeCheck.answer('«еЁ» — палиндром?'))
    assert_nil PalindromeCheck.answer('«!» — палиндром?')
    assert_nil PalindromeCheck.answer('«топот» — палиндром? И переведи.')
    assert_nil PalindromeCheck.answer('Придумай десять палиндромов.')
  end
  def test_contextual_pair_is_only_checked_with_a_relevant_bot_reply
    parent = {'role'=>'bot','msg'=>'Разбираем палиндромы. Например, слово «топор».'}
    assert_match(/«ропот»/, PalindromeCheck.answer('Топор — порог.',reply:parent))
    assert_match(/\AДа/, PalindromeCheck.answer('Ропот — топор.',reply:parent))
    assert_nil PalindromeCheck.answer('Казак — шалаш.',reply:parent)
    assert_nil PalindromeCheck.answer('Топор — порог.',reply:parent.merge('role'=>'user'))
    assert_nil PalindromeCheck.answer('Топор — порог.',reply:parent.merge('msg'=>'Острый топор.'))
    assert_nil PalindromeCheck.answer('Ха!',reply:parent)
    assert_match(/\AДа/, PalindromeCheck.answer('Это палиндром?',reply:parent.merge('quote'=>'Топот')))
  end
end

require_relative '../lib/palindrome_list'
class PalindromeListTest < Minitest::Test
  def test_list_drops_nonpalindromes_and_deduplicates_before_counting
    draft = "1. Роза\n2. «А луна канула» — фраза.\n3. А ЛУНА КАНУЛА!\n4. Кот"
    assert_equal "Подходящих примеров — 1 из 3.\n1. А луна канула",
      PalindromeList.validate('Дай 3 палиндрома про луну',draft)
    assert_equal '1. А луна канула', PalindromeList.validate('Дай палиндромы про луну',draft)
  end

  def test_does_not_repeat_supplied_examples_or_pad_requested_style_with_other_words
    q="Нужно несколько палиндромов, например\nА луна канула\nУ дуба буду"
    assert_equal '1. Шалаш', PalindromeList.validate(q,"- А луна канула\n- Шалаш")
    assert_equal 'Не смог подобрать ни одного подходящего палиндрома.',
      PalindromeList.validate('Придумай палиндромы про радугу',"- радуга\n- гроза")
  end

  def test_preserves_other_tasks_and_plain_failures
    ['Объясни 10 палиндромов','Дай 10 палиндромов и переведи их','Кто обсуждал палиндромы?', 'Какие 10 палиндромов мы обсуждали вчера?', 'Не придумывай 10 палиндромов'].each do |q|
      assert_equal "1. пример", PalindromeList.validate(q,"1. пример")
    end
    assert_equal 'Нет связи.', PalindromeList.validate('Дай 10 палиндромов','Нет связи.')
  end
end
