require 'minitest/autorun'
require_relative '../lib/suno_arrangement'

class SunoArrangementTest < Minitest::Test
  def test_gender_preserves_delivery_register_and_mix
    tags = 'deep clean male bass-baritone, solemn radio announcer delivery, centered dry lead vocal'
    assert_equal tags, SunoArrangement.style("#{tags}, female vocals, choir, instrumental", '',
      instrumental: false, gender: 'm', limit: 1000)
  end

  def test_voice_in_brief_preserves_compatible_details_without_gender_control
    brief = 'deadpan spoken-sung male vocal, art-rock'
    assert_equal "#{brief}, deadpan Russian male baritone", SunoArrangement.style(
      'deadpan Russian male baritone, female soprano, duet', brief, instrumental: false, limit: 1000)
  end

  def test_specific_register_rejects_competing_ranges_but_keeps_instruments
    assert_equal 'solo female contralto, dry contralto vocal, tenor sax', SunoArrangement.style(
      'dry contralto vocal, soprano, male tenor, tenor sax', 'solo female contralto',
      instrumental: false, gender: 'f', limit: 1000)
  end

  def test_excluded_duet_preserves_a_requested_single_voice
    assert_equal 'female vocals, no duet, warm female alto', SunoArrangement.style(
      'warm female alto, choir, male vocals', 'female vocals, no duet',
      instrumental: false, gender: 'f', limit: 1000)
  end

  def test_instrumental_never_adds_vocal_tags
    assert_equal 'instrumental, organ', SunoArrangement.style(
      'baritone, dry lead vocal, organ, choir', '', instrumental: true, limit: 1000)
  end
end
