require_relative 'test_helper'
require 'yaml'
require_relative '../lib/agent/tools/_suno_language_rule'

# Regression guards for two coordinated changes:
#
# 1. The `lyrics` setting pins the model, reasoning effort and completion cap.
#
# 2. The Suno-bound "genre-language rule" — the language of the SUNG text
#    follows the GENRE'S native language, not the user's request language.
#    Russian-origin genres (chastushka, шансон, бардовская, советский
#    рок/панк/эстрада) → Russian. Anglo/global genres (rock, metal, pop,
#    surf rock, blues, jazz, hip-hop, country, electronic) → English by
#    default, even if the user asked in Russian. Section markers
#    ([Verse], [Chorus]) and bracketed stage directions are always
#    English regardless. User can override explicitly. Catalysing case:
#    prod task 977 ("Сёрф против Картелей") composed Russian-language
#    stage directions for a surf-rock instrumental — the genre-language
#    rule disallows that.
#
# The rule lives word-for-word as the SUNO_LANGUAGE_RULE_RU constant in
# lib/agent/tools/_suno_language_rule.rb, interpolated into all three
# Suno-bound tool descriptions (compose_song, add_vocals, cover_audio)
# AND duplicated into the YAML lyrics_prompt template. The duplication
# in YAML is unavoidable (no Ruby interpolation in YAML), so this test
# pins both copies.
class SunoLanguagePolicyTest < BotTest
  ROOT = File.expand_path('..', __dir__)

  # Stable phrases drawn from SUNO_LANGUAGE_RULE_RU. Picked to be
  # robust to minor punctuation/formatting tweaks but tight enough that
  # accidentally dropping the rule from a site would fail the test.
  RULE_TOKENS = [
    /русско-говорящ/i,                 # Russian-genres branch
    /частушк/i,                         # Russian-genre exemplar
    /surf rock|rock, metal, pop/i,     # non-Russian-genre exemplar
    /английск.{0,40}по умолчанию/i,    # English-by-default branch
    /в квадратных скобках/i,
    /section markers/i,                 # stage-directions sub-rule
    /override/i,                        # user-override escape hatch
  ].freeze

  def setup
    super
    @settings = YAML.load_file(File.join(ROOT, 'config/settings.common.yml'))
  end

  def test_lyrics_setting_uses_gpt_sol_with_bounded_reasoning
    lyrics = @settings.dig('chat_gpt', 'settings', 'lyrics')
    refute_nil lyrics, 'chat_gpt.settings.lyrics block must exist'
    assert_equal 'openai', lyrics['provider']
    assert_equal 'gpt-6.2-sol', lyrics['model']
    assert_equal 'low', lyrics.dig('completion_options', 'openai', 'reasoning_effort')
    assert_equal 16000, lyrics.dig('completion_options', 'openai', 'max_completion_tokens')
  end

  def test_lyrics_setting_has_pricing_entry
    model = @settings.dig('chat_gpt', 'settings', 'lyrics', 'model')
    pricing = @settings.dig('chat_gpt', 'pricing', model)
    refute_nil pricing, "Pricing must be configured for #{model}"
    %w[input output cache_read].each { |k| assert pricing[k], "pricing.#{k} missing" }
  end

  # --- 2. Genre-language rule baked into prompts/descriptions ---

  def assert_rule_present(haystack, site_label)
    RULE_TOKENS.each do |re|
      assert_match re, haystack, "[#{site_label}] missing rule fragment matching #{re.inspect}"
    end
  end

  def test_canonical_rule_constant_carries_all_required_tokens
    # Pins the constant itself — if a refactor narrows the rule, this
    # test fails before we accidentally narrow it everywhere via the
    # downstream interpolations.
    assert_rule_present(SUNO_LANGUAGE_RULE_RU, 'SUNO_LANGUAGE_RULE_RU constant')
  end

  def test_lyrics_prompt_template_states_genre_language_rule
    template = @settings.dig('suno', 'lyrics_prompt').to_s
    refute_empty template, 'suno.lyrics_prompt must exist'
    assert_rule_present(template, 'config/settings.common.yml suno.lyrics_prompt')
  end

  # The Ruby tool files reference the canonical constant by name —
  # interpolation happens at load time, so the rule text doesn't appear
  # verbatim in the source. We pin the constant's content separately
  # (test_canonical_rule_constant_carries_all_required_tokens above);
  # here we just verify the file imports + references the constant.
  def test_compose_song_tool_carries_rule_and_keeps_verbatim_lyrics_separate
    src = File.read(File.join(ROOT, 'lib/agent/tools/suno.rb'))
    assert_match(/require_relative\s+['"]_suno_language_rule['"]/, src,
                 'compose_song must require the canonical rule file')
    assert_match(/SUNO_LANGUAGE_RULE_RU/, src)
    assert_match(/'lyrics'.*дословный текст.*без изменений/i, src)
  end

  def test_genre_correction_distinguishes_the_target_from_the_undesired_render
    require_relative '../lib/agent/tool_registry'
    require_relative '../lib/agent/tool_result'
    require_relative '../lib/agent/tools/suno'
    require_relative '../lib/rate_limiter'

    brief = 'Слова пусть останутся. Это не хэви металл, а какой-то пауэр металл.'
    assert_equal ['heavy metal', 'power metal'], SunoSongBrief.genre_correction(brief)
    assert_nil SunoSongBrief.genre_correction('Сделай не хэви металл, а пауэр металл.')
    args = { 'genre' => 'power metal', 'negative_tags' => 'heavy metal, хэви-металл, synth' }
    SunoToolModel.stub(:resolve, ['V6_WILD', nil]) do
      RateLimiter.stub(:exceeded?, false) do
        outcome = Agent::ToolRegistry.find('compose_song').handler.call(args, { chat_id: 501, request_text: brief })
        assert_equal 'queued', outcome.action_status
      end
    end
    params = BackgroundTask.find_by!(chat_id: 501, task_type: 'suno_generate').params_hash
    assert_equal 'heavy metal', params['genre']
    assert_equal 'synth, power metal', params['negative_tags']
  end

  def test_add_vocals_tool_carries_rule_via_canonical_constant
    src = File.read(File.join(ROOT, 'lib/agent/tools/add_vocals.rb'))
    assert_match(/SUNO_LANGUAGE_RULE_RU/, src,
                 'add_vocals must reuse the canonical constant')
  end

  def test_cover_audio_tool_carries_rule_via_canonical_constant
    src = File.read(File.join(ROOT, 'lib/agent/tools/cover_audio.rb'))
    assert_match(/SUNO_LANGUAGE_RULE_RU/, src,
                 'cover_audio must reuse the canonical constant')
    # cover_audio has both `lyrics` and `topic` params — both feed Suno's
    # prompt field. Two interpolations expected, not just one.
    matches = src.scan(/SUNO_LANGUAGE_RULE_RU/).size
    assert_operator matches, :>=, 2,
                    "cover_audio must apply the rule to both `lyrics` and `topic` (saw #{matches} interpolation(s))"
  end
end
