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
require_relative '../lib/suno_client'
require_relative '../lib/agent/tools/suno'
require_relative '../lib/agent/song_revision'

# Tests for compose_song's `theme`-vs-`lyrics` split.
#
# Pre-split, compose_song's primary content arg was `lyrics` and the
# agent (running on the `agent` setting = DeepSeek) inline-composed lyrics
# every time. That bypassed the dedicated `lyrics` setting (Sonnet) — so
# the Sonnet upgrade was effectively dead code.
#
# Post-split: the agent fills `theme` (a short topic phrase) and leaves
# `lyrics` empty by default. SunoTaskHandler#compose_and_submit_generate
# sees nil/empty lyrics and routes through the Sonnet composer
# (`unless p['lyrics']` branch). The agent only fills `lyrics` when the
# user gave verbatim text or is editing a previously-generated song.
#
# These tests pin the params persisted to the BackgroundTask — the
# downstream handler path is exercised in suno_handler_chain_test.
class ComposeSongToolTest < BotTest
  CHAT = -1234567895

  def setup
    super
    @tool = Agent::ToolRegistry.find('compose_song')
    @user = OpenStruct.new(uid: 999, role: 'member')
  end

  def call_tool(args = {}, forum_thread_id: nil, context: {}, **keyword_args)
    args = keyword_args if args.empty? && !keyword_args.empty?
    ctx = { chat_id: CHAT, user: @user, forum_thread_id: forum_thread_id }.merge(context)
    @tool.handler.call(args, ctx)
  end

  def test_title_is_optional_and_only_named_tracks_show_a_name_in_the_receipt
    assert @tool.parameters['title'][:optional]
    [true, false].each do |instrumental|
      queued = call_tool('instrumental' => instrumental, 'theme' => 'Ночной поезд', 'title' => ' ')
      assert_nil last_song_params['title']
      refute_includes queued.user_text, '«'
      titled = call_tool('instrumental' => instrumental, 'title' => 'Окно & снег')
      assert_equal 'Окно & снег', last_song_params['title']
      assert_includes titled.user_text, '«Окно & снег»'
    end
    call_tool({ 'title' => 'Песня от 42FM' }, context: { request_text: 'Назови «Песня от 42FM»' })
    assert_equal 'Песня от 42FM', last_song_params['title']
  end

  def test_record_a_named_draft_recovers_only_the_requested_title_for_its_words
    rows = [
      { id: 1, role: 'user', who: { uid: @user.uid }, msg: 'Изучи группу и напиши в их стиле песню «Смена караула»' },
      { id: 2, role: 'bot', reply_to: 1, msg: "Вот текст.\n\n**Смена караула**\n\n[Куплет 1]\nВечер тих.\nГород спит." }
    ]
    ctx = { user_initiated: true, reply_to_message_id: 2, request_text: 'Ну так запиши её', image_prompt_context: rows.to_json }
    args = { 'theme' => 'Песня «Смена караула»', 'lyrics' => "[Verse 1]\nВечер тих.\nГород спит." }
    receipt = call_tool(args, context: ctx)
    assert_equal 'Смена караула', last_song_params['title']
    assert_includes receipt.user_text, '«Смена караула»'

    call_tool(args.merge('title' => 'Ночной дозор'), context: ctx)
    assert_equal 'Ночной дозор', last_song_params['title']
    call_tool(args.merge('lyrics' => 'Другая песня'), context: ctx)
    assert_nil last_song_params['title']
    call_tool(args, context: ctx.merge(original_request_text: 'Запиши, придумай новое название'))
    assert_nil last_song_params['title']
    rows << { id: 3, role: 'user', who: { uid: @user.uid }, msg: 'Перепиши текст' }
    rows << rows[1].merge(id: 4, reply_to: 3, msg: rows[1][:msg].sub('Вечер тих.', 'Поезд стих.'))
    call_tool({ 'lyrics' => "Поезд стих.\nГород спит." },
              context: ctx.merge(reply_to_message_id: nil, image_prompt_context: rows.to_json))
    assert_equal 'Смена караула', last_song_params['title']

    rows.first[:who][:uid] += 1
    call_tool(args, context: ctx.merge(image_prompt_context: rows.to_json))
    assert_nil last_song_params['title']
  end

  def test_precise_music_selects_regular_61_and_keeps_user_controls
    receipt = call_tool('music_requirements' => 'D Dorian, 5/4, male baritone', 'vocal_gender' => 'm')
    job = BackgroundTask.find(receipt.task_id).params_hash
    assert_equal 'V6_1', job['model']
    assert_equal({ 'style_weight' => 0.85, 'weirdness_constraint' => 0.25,
                   'variety' => 0, 'vocal_gender' => 'm' }, job['controls'])
    call_tool('music_requirements' => 'male verse, female chorus', 'model' => 'V6_1_WILD',
              'style_weight' => 0, 'weirdness_constraint' => 1, 'variety' => 4, 'vocal_gender' => 'm')
    assert_equal 'V6_1_WILD', last_song_params['model']
    assert_equal({ 'style_weight' => 0, 'weirdness_constraint' => 1, 'variety' => 4 }, last_song_params['controls'])
    call_tool('genre' => 'rock')
    refute last_song_params.key?('controls')
    assert_nil last_song_params['model']
  end

  def test_labeled_style_comes_from_user_before_model_and_voice_selection
    style = 'Dramatic dark synth-rock, upbeat electro-pop, fierce and passionate female vocals, ' \
            'defiant and confrontational tone with hidden affection, emotional intensity, driving bassline, theatrical, catchy, 130 bpm'
    lyrics = "[Verse]\nМой город спит\n[Outro]\nЯ рядом."
    request = "сделай трек:\n\nStyle: #{style}\n\nLyrics:\n\n#{lyrics}"
    args = { 'lyrics' => lyrics, 'music_requirements' => 'dark synth-rock, female vocals, defiant tone, 130 bpm' }
    call_tool(args, context: { request_text: request, original_request_text: "бот #{request}" })
    job = last_song_params
    assert_equal true, job['explicit_style']
    assert_equal style, job['music_requirements']
    assert_equal lyrics, job['lyrics']
    assert_equal 'V6_1', job['model']
    assert_equal 'f', job.dig('controls', 'vocal_gender')
    assert_equal 0, job.dig('controls', 'variety')
  end

  def test_style_boundaries_followups_and_exclusions
    style = "бит,  C#m | A | E | C#m\r\nмягкий звук"
    call_tool({}, context: { request_text: "Спой\r\nСтиль музыки:\r\n#{style}\r\nТекст песни:\r\nСлова" })
    assert_equal style, last_song_params['music_requirements']
    call_tool({}, context: { request_text: "Style: old sound", original_request_text: "Замени\nSTYLE: new sound\nTitle: Song" })
    assert_equal 'new sound', last_song_params['music_requirements']
    call_tool({ 'artist' => 'M83', 'negative_tags' => 'choir' },
      context: { request_text: "Style: M83-inspired shimmer, styleWeight=0.9, synths\nNegative tags: choir" })
    assert_equal 'shimmer, synths', last_song_params['music_requirements']
    assert_equal 'choir', last_song_params['negative_tags']
    call_tool({}, context: { request_text: "Style: warm folk\n[Verse]\nMy words" })
    assert_equal 'warm folk', last_song_params['music_requirements']
  end

  def test_no_section_text_or_negative_tags_in_positive_style
    ['Куплет 1:', 'Verse 2:', 'Припев:', 'Pre-Chorus:'].each do |section|
      call_tool({ 'lyrics' => "[Verse]\nSong words" },
        context: { request_text: "Стиль: блюз\n#{section}\nSong words" })
      assert_equal 'блюз', last_song_params['music_requirements'], section
    end
    ['negativeTags', 'negative_tags', 'Negative Tags', 'Negative tags', 'Исключения'].each do |field|
      call_tool({ 'negative_tags' => 'rap, metal' },
        context: { request_text: "Style: jazz\n#{field}: rap, metal\nLyrics: One" })
      assert_equal 'jazz', last_song_params['music_requirements'], field
      assert_equal 'rap, metal', last_song_params['negative_tags']
    end
  end

  def test_ordinary_briefs_and_style_mentions_in_lyrics_do_not_lock_style
    lyrics = "Сияет небо\nStyle: dance"
    ["Lyrics:\n#{lyrics}", "Спой дословно:\n#{lyrics}", "Стиль:\n\nТекст: снег",
     'Напиши песню про стиль: танцы', "Style: jazz\nStyle: rock"].each do |text|
      call_tool({ 'lyrics' => lyrics, 'music_requirements' => '6/8' }, context: { request_text: text })
      refute last_song_params.key?('explicit_style'), text
      assert_equal '6/8', last_song_params['music_requirements']
    end
  end

  def test_explicit_style_is_never_silently_truncated
    assert_match(/1000/, call_tool({}, context: { request_text: "Style: #{'x' * 1001}" }))
    assert_equal 0, BackgroundTask.count
    call_tool({ 'instrumental' => true }, context: { request_text: "Style: #{'x' * 1000}" })
    assert_equal 'x' * 1000, last_song_params['music_requirements']
  end

  def test_explicit_voice_survives_missing_or_wrong_tool_field
    # The router put the voice in the style alone for the reported blues request.
    args = { 'music_requirements' => 'E7, deep raspy male vocals', 'negative_tags' => 'female vocals' }
    call_tool(args, context: { request_text: 'Напиши блюз, чтоб пел глубокий мужской хриплый голос, всё в E' })
    assert_equal 'm', last_song_params.dig('controls', 'vocal_gender')
    assert_equal 0, last_song_params.dig('controls', 'variety')
    assert_equal args['music_requirements'], last_song_params['music_requirements']

    { 'Спой низким женским голосом' => 'f', 'Пусть поёт мужчина' => 'm',
      'Вокал — женский' => 'f', 'Пусть поет девушка' => 'f',
      'Use a gritty male lead vocal' => 'm', 'Sung by a woman' => 'f',
      'No female vocals, use male vocals' => 'm', 'женский вокал, без мужского голоса' => 'f'
    }.each do |request, expected|
      call_tool({ 'vocal_gender' => expected == 'm' ? 'f' : 'm' }, context: { request_text: request })
      assert_equal expected, last_song_params.dig('controls', 'vocal_gender'), request
    end
  end

  def test_excluded_duets_and_tenor_sax_do_not_cancel_the_requested_voice
    ['женский вокал без дуэта', 'female vocals, no duet', 'женский вокал с тенор-саксофоном'].each do |request|
      call_tool({ 'music_requirements' => 'female vocals, tenor saxophone' }, context: { request_text: request })
      assert_equal 'f', last_song_params.dig('controls', 'vocal_gender'), request
    end
  end

  def test_voice_changes_in_followups_and_revisions
    call_tool({ 'vocal_gender' => 'm' }, context: { request_text: 'Спой мужским голосом',
      original_request_text: 'А теперь женским вокалом' })
    assert_equal 'f', last_song_params.dig('controls', 'vocal_gender')
    call_tool({}, context: { original_request_text: 'запускай',
      song_revision: { request: 'Сделай быстрее с мужским вокалом', lyrics: 'same lyrics' } })
    assert_equal 'm', last_song_params.dig('controls', 'vocal_gender')
  end

  def test_no_voice_guess_from_content_or_exclusions
    args = { 'theme' => 'female singer', 'music_requirements' => 'metal, male vocals',
             'lyrics' => 'I heard a female voice', 'negative_tags' => 'male vocals' }
    ['Спой «Мужской голос»', 'Sing I heard a female voice', 'Блюз про мужчину',
     'Без женского вокала', 'No male vocals', 'Спой про певицу', 'Напиши песню про то, как поёт мужчина'].each do |request|
      call_tool(args, context: { request_text: request })
      assert_nil last_song_params.dig('controls', 'vocal_gender'), request
    end
    ['Male vocals in verses and female in the chorus', 'Спой с женским вокалом и мужским припевом',
     'дуэт, мужской вокал в куплете', 'male and female voices', 'мужской и женский вокал',
     'male vocals in verse, female vocals in chorus', 'Без мужского голоса'].each do |request|
      call_tool({ 'vocal_gender' => 'm' }, context: { request_text: request })
      assert_nil last_song_params.dig('controls', 'vocal_gender'), request
    end
    call_tool({ 'instrumental' => true }, context: { request_text: 'Инструментал к песне с женским вокалом' })
    assert_nil last_song_params.dig('controls', 'vocal_gender')
  end

  def test_key_omitted_from_tool_arguments_controls_the_entire_instrumental_brief
    request = 'Сочини весёлый инструментальный прогрессив-сёрф-рок в си миноре'
    args = { 'genre' => 'прогрессив-сёрф-рок', 'instrumental' => true, 'theme' => 'Сёрф-рок в си миноре' }
    call_tool(args, context: { request_text: request })
    job = last_song_params
    assert_equal 'B minor', job['music_requirements']
    assert_equal 'V6_1', job['model']
    assert_equal({ 'style_weight' => 0.85, 'weirdness_constraint' => 0.25, 'variety' => 0 }, job['controls'])
    refute job.key?('midi')
    style = SunoArrangement.style('surf rock, D major, B minor, tremolo', job['music_requirements'],
                                  instrumental: true, limit: 1000)
    assert_equal 'instrumental, B minor, surf rock, tremolo', style
  end

  def test_key_recovery_preserves_explicit_choices_and_other_constraints
    call_tool({ 'model' => 'V6_1_WILD', 'style_weight' => 0, 'music_requirements' => '150 BPM' },
              context: { request_text: 'Спой в фа-диез миноре, 150 BPM на Wild' })
    assert_equal 'F# minor, 150 BPM', last_song_params['music_requirements']
    assert_equal 'V6_1_WILD', last_song_params['model']
    assert_equal 0, last_song_params.dig('controls', 'style_weight')
    call_tool({ 'music_requirements' => 'Eb major, 6/8' }, context: { request_text: 'В ми-бемоль мажоре' })
    assert_equal 'Eb major, 6/8', last_song_params['music_requirements']
    call_tool({ 'instrumental' => true }, context: { request_text: 'Сделай сёрф-рок без вокала в си миноре' })
    assert_equal 'B minor', last_song_params['music_requirements']
    call_tool({ 'instrumental' => true }, context: { request_text: 'Play a waltz in E♭ major' })
    assert_equal 'Eb major', last_song_params['music_requirements']
    call_tool({ 'instrumental' => true }, context: { request_text: 'Создай в ре миноре', original_request_text: 'Запусти в ля мажоре' })
    assert_equal 'A major', last_song_params['music_requirements']
  end

  def test_key_recovery_skips_ambiguous_mentions_and_generated_metadata
    ['Сыграй сёрф-рок', 'Только не в си миноре', 'Песня «В си миноре»',
     'Write a song about living in a major city', 'Play in C major then in D minor', 'Спой про минорное настроение'].each do |request|
      call_tool({ 'theme' => 'В си миноре', 'title' => 'B minor' }, context: { request_text: request })
      assert_nil last_song_params['music_requirements'], request
      assert_nil last_song_params['model'], request
      refute last_song_params.key?('controls'), request
    end
    call_tool({ 'lyrics' => 'В си миноре я пою' }, context: { request_text: "Спой дословно:\nВ си миноре я пою" })
    assert_nil last_song_params['music_requirements']
  end

  def test_bad_controls_and_incompatible_midi_never_enqueue
    score = { 'midi_bpm' => 96, 'midi_bars' => ['5/4 3+2 D3,F3,A3,C4', '7/8 2+2+3 G2,B2,D3'] }
    invalid = [{ 'style_weight' => 1.01 }, { 'weirdness_constraint' => 0.015 }, { 'variety' => 1.5 },
               { 'vocal_gender' => 'other' }, score.except('midi_bpm'), score.merge('max_mode' => true),
               score.merge('lyrics' => 'Exact', 'vocal_gender' => 'm'), score.merge('chorus' => 'Exact', 'style_weight' => 0.8),
               score.merge('variety' => 0), score.merge('midi_bars' => ['7/8 3+2 C4'])]
    invalid << { 'instrumental' => true, 'music_requirements' => 'a' * 987 }
    invalid << { 'negative_tags' => 'a' * 1001 }
    invalid.each { |args| assert_kind_of String, call_tool(args, context: { request_text: 'Сделай с MIDI' }) }
    assert_equal 0, BackgroundTask.count
    call_tool(score.merge('instrumental' => true))
    assert_equal score, last_song_params['midi']
    assert_equal 'V6_1', last_song_params['model']
    refute last_song_params.key?('controls')
    call_tool(score.merge('model' => 'V6'), context: { request_text: 'Песня с миди' })
    assert_equal 'V6_WILD', last_song_params['model']
  end

  def test_only_declared_timing_can_enable_scoring_and_exclusions_win
    args = { 'midi_mix' => true, 'score_cover' => true, 'midi_bpm' => 120, 'midi_bars' => ['3/4 3 C3,E3,G3'] * 4,
             'midi_cues' => ['1 Море', '3 Парус'], 'lyrics' => "Море тихое\nПарус белый" }
    call_tool(args.merge('vocal_timing' => 'standard'), context: { request_text: 'Спой песню' })
    refute last_song_params.key?('score_cover')
    refute last_song_params.key?('midi')
    ['без MIDI', 'MIDI не используй', 'Миди не надо', 'MIDI off'].each do |request|
      call_tool(args.merge('vocal_timing' => 'tempo_change'), context: { request_text: request })
      refute last_song_params.key?('score_cover')
      refute last_song_params.key?('midi')
    end
    score = args.slice('midi_bpm', 'midi_bars')
    [['1 Лес'], ['3 Море', '2 Парус'], ['5 Парус']].each do |invalid|
      assert_raises(ArgumentError) { SunoGuide.cues(score.merge('midi_cues' => invalid), args['lyrics']) }
    end
    assert_raises(ArgumentError) { SunoMidi.performance(score.merge('midi_bpm' => 240)) }
  end

  def test_artist_list_is_removed_from_both_style_sources
    style = SunoArrangement.style('like Alpha, Gamma, reverb', 'Beta, jazz', artist: 'Alpha, Beta; Gamma',
                                  instrumental: false, limit: 1000)
    assert_equal 'jazz, reverb', style
  end

  def test_agent_selects_timing_by_musical_need_without_a_midi_keyword
    request = 'Спой женским голосом. После четырёх тактов 3/4 перейди на 4/4 и замедлись до 80.'
    args = { 'vocal_timing' => 'meter_change', 'lyrics' => "Море тихое\nПарус белый" }
    receipt = call_tool(args, context: { request_text: request })
    assert_includes receipt.user_text, 'оба дубля без обработки'
    params = last_song_params
    assert params['score_cover']
    assert_equal 'V6_1', params['model']
    assert_equal 'f', params.dig('controls', 'vocal_gender')
    assert_equal args['lyrics'], params['lyrics']
    refute params.key?('midi')

    call_tool({ 'vocal_timing' => 'tempo_change', 'midi_bars' => ['4/4 4 C3'], 'midi_bpm' => 80 },
              context: { request_text: 'Сочини песню с ритенуто' })
    assert last_song_params['score_cover']
    assert_nil last_song_params['lyrics']
    refute last_song_params.key?('midi'), 'a short sketch cannot stand in for the whole song'

    call_tool(args, context: { request_text: request, original_request_text: 'Теперь без MIDI' })
    refute last_song_params.key?('score_cover')
    call_tool(args.merge('vocal_timing' => 'standard'), context: { request_text: 'Спой в 3/4 при 96 BPM' })
    refute last_song_params.key?('score_cover')
    call_tool(args.merge('instrumental' => true), context: { request_text: 'Инструментал в 3/4' })
    refute last_song_params.key?('score_cover')
  end

  def test_dynamics_selects_scoring_without_an_explicit_midi_request
    call_tool({ 'vocal_timing' => 'dynamics' }, context: { request_text: 'Спой нарастающим крещендо' })
    assert last_song_params['score_cover']
    assert_equal 'dynamics', last_song_params['vocal_timing']
  end

  def test_mix_respects_reference_only_and_keep_backing_requests
    args = { 'midi_mix' => true, 'score_cover' => true, 'midi_bpm' => 120, 'midi_bars' => ['4/4 4 C3'] * 4,
             'midi_cues' => ['1 Море'], 'lyrics' => 'Море тихое' }
    call_tool(args.merge('vocal_timing' => 'fixed_backing'), context: { request_text: 'Сохрани MIDI-фонограмму, спой песню' })
    assert last_song_params['score_cover']
    call_tool(args.merge('vocal_timing' => 'phrase_sync'), context: { request_text: 'Спой с MIDI-референсом' })
    refute last_song_params.key?('score_cover')
    refute last_song_params['midi'].key?('midi_cues')
  end

  def test_explicit_midi_keeps_supplied_words_and_chorus
    score = { 'midi_bpm' => 120, 'midi_bars' => ['4/4 2+2 - | C4:3/8 D4:1/8 -:1/2', '@80 3/4 3 D3,F3,A3'] }
    %w[lyrics chorus].each do |field|
      text = "С го́лоса в но́ту\nИ сно́ва домой."
      receipt = call_tool(score.merge(field => text), context: { request_text: "Спой с MIDI\n#{text}" })
      assert_includes receipt.user_text, 'может изменить слова'
      assert_equal text, last_song_params[field]
      assert_equal score, last_song_params['midi']
      assert_equal 'V6_1', last_song_params['model']
      refute last_song_params.key?('controls')
    end
    call_tool(score, context: { song_revision: { request: 'Сохрани слова и добавь миди', lyrics: 'Всё как было' } })
    assert_equal score, last_song_params['midi']
    assert_equal 'Всё как было', last_song_params['lyrics']
  end

  def test_lyrics_and_opt_out_do_not_request_midi
    args = { 'midi_bpm' => 96, 'midi_bars' => ['3/4 3 G3'], 'lyrics' => 'Я играю MIDI' }
    call_tool(args, context: { request_text: "Спой дословно:\nЯ играю MIDI" })
    refute last_song_params.key?('midi')
    ['Спой, не используй MIDI', 'Спой про MIDI и гитары', 'Do not use MIDI', 'Песня «С MIDI»'].each do |request|
      call_tool(args, context: { request_text: request })
      refute last_song_params.key?('midi'), request
    end
    call_tool(args.merge('title' => 'MIDI'), context: { request_text: 'Спой с MIDI. Назови MIDI' })
    assert_equal 96, last_song_params.dig('midi', 'midi_bpm')
    call_tool(args, context: { request_text: 'Сделай с MIDI', original_request_text: 'Теперь без MIDI' })
    refute last_song_params.key?('midi')
  end

  def test_vocal_chords_alone_do_not_opt_into_non_custom_lyrics
    args = { 'music_requirements' => 'Eb | Cm7 | Abmaj7 | Bb7 | Eb', 'vocal_gender' => 'm',
             'midi_bpm' => 108, 'midi_bars' => ['6/8 3+3 Eb3,G3,Bb3'] }
    call_tool(args, context: { request_text: 'Спой тенором в 6/8 под аккорды Eb Cm7 Abmaj7 Bb7 Eb' })
    refute last_song_params.key?('midi')
    assert_equal 'm', last_song_params.dig('controls', 'vocal_gender')
    assert_equal args['music_requirements'], last_song_params['music_requirements']
    call_tool(args.except('vocal_gender'), context: { request_text: 'Спой с MIDI-референсом' })
    assert_equal 108, last_song_params.dig('midi', 'midi_bpm')
  end

  def test_midi_requested_in_routed_followup_retains_the_score
    call_tool({ 'midi_bpm' => 80, 'midi_bars' => ['4/4 4 E3,G3,B3'] },
              context: { request_text: 'Спой про маяк', original_request_text: 'Запускай с MIDI' })
    assert_equal 80, last_song_params.dig('midi', 'midi_bpm')
  end

  def test_original_cadence_survives_router_dropping_the_last_chord
    literal = 'Eb, Cm7, Abmaj7, Bb7, Eb'
    call_tool({ 'music_requirements' => '6/8, 4-bar chord loop: Eb | Cm7 | Abmaj7 | Bb7' },
              context: { request_text: "Спой про ключ. Аккорды #{literal}." })
    assert_equal "6/8, #{literal}", last_song_params['music_requirements']
    assert_equal 'C | G | Am', SunoArrangement.restore_cadence(literal, 'C | G | Am')
  end

  def test_cadence_repair_leaves_annotated_chords_alone
    source = 'C | G | Am | C'
    ['C | G | Am (2 beats) | C', 'C | G | Am | C', 'C (2 beats) | C | G | Am'].each do |annotated|
      assert_equal annotated, SunoArrangement.restore_cadence(source, annotated)
    end
  end

  def test_repeat_tool_calls_and_replayed_message_share_a_durable_receipt
    ctx = { message_id: 46, user_initiated: true }
    brief = { 'theme' => 'summer rain', 'genre' => 'rock' }
    first = call_tool(brief, context: ctx)
    again = call_tool(brief.to_a.reverse.to_h, context: ctx)
    assert_equal first.task_id, again.task_id
    BackgroundTask.find(first.task_id).mark_failed!('fixture')
    replay = call_tool(brief.merge('instrumental' => false), context: ctx.dup)
    assert_equal first.task_id, replay.task_id
    assert_equal 'failed', replay.action_status
    assert_equal 1, BackgroundTask.where(chat_id: CHAT).count
    refute_equal first.task_id, call_tool(brief.merge('theme' => 'winter snow'), context: ctx).task_id
    refute_equal first.task_id, call_tool(brief, context: ctx.merge(message_id: 47)).task_id
  end

  def test_implicit_defaults_and_ignored_fields_reuse_the_effective_song_brief
    ctx = { message_id: 46, user_initiated: true }
    first = call_tool({ 'theme' => ' дождь ', 'instrumental' => true }, context: ctx)
    with_rate_limited_suno do
      replay = call_tool({ 'theme' => 'дождь', 'instrumental' => true, 'genre' => 'рок',
                           'lyrics' => 'ignored for an instrumental', 'title' => 'Песня от 42FM' }, context: ctx)
      assert_equal first.task_id, replay.task_id
    end
    refute_equal first.task_id, call_tool({ 'theme' => 'дождь', 'genre' => 'джаз' }, context: ctx).task_id
  end

  def test_confirmed_brief_and_original_share_one_job_in_either_order
    [false, true].each_with_index do |confirmation_first, index|
      id = 80 + index
      original = { message_id: id, song_brief_id: id, user_initiated: true, request_text: 'Весенний эфир' }
      confirmation = original.merge(message_id: id + 100)
      order = confirmation_first ? [confirmation, original] : [original, confirmation]
      first = call_tool({ 'title' => 'Эфир' }, context: order.first)
      retry_result = call_tool({ 'title' => 'Весна' }, context: order.last)
      assert_equal first.task_id, retry_result.task_id
      assert_equal 1, BackgroundTask.where(chat_id: CHAT, song_request_key: "song-brief:#{id}").count
    end
  end

  def test_database_rejects_a_duplicate_key_and_allows_it_in_another_chat
    ctx = { message_id: 46, user_initiated: true }
    result = call_tool({ 'theme' => 'summer rain' }, context: ctx)
    task = BackgroundTask.find(result.task_id)
    assert_raises(ActiveRecord::RecordNotUnique) { task.dup.save! }
    other = task.dup
    other.chat_id = CHAT - 1
    assert other.save!
  end

  def test_forum_thread_is_persisted
    call_tool({ 'theme' => 'thread song', 'title' => 'Thread' }, forum_thread_id: 41)
    assert_equal 41, last_song_params['forum_thread_id']
  end

  def last_song_params
    BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').last.params_hash
  end

  # --- theme → topic mapping (the route that triggers Sonnet composition) ---

  def test_theme_arg_persists_as_topic_in_task_params
    call_tool('theme' => 'про усталого программиста и его кота',
              'tags'  => 'indie folk', 'title' => 'Программист',
              'genre' => 'фолк')
    p = last_song_params
    assert_equal 'про усталого программиста и его кота', p['topic']
  end

  def test_empty_lyrics_arg_persists_as_nil_so_handler_routes_through_sonnet
    call_tool('theme' => 'про любовь', 'lyrics' => '',
              'tags' => 'pop', 'title' => 'Love', 'genre' => 'поп')
    p = last_song_params
    # Handler's guard is `unless p['lyrics']`. `""` is truthy in Ruby, so
    # an unnormalised empty-string would skip Sonnet entirely — the agent
    # tool must persist nil for the guard to fire.
    assert_nil p['lyrics'], 'empty `lyrics` arg must persist as nil to trigger Sonnet composition'
    assert_equal 'про любовь', p['topic']
  end

  def test_whitespace_only_lyrics_arg_persists_as_nil
    call_tool('theme' => 'про осень', 'lyrics' => "   \n\t  ",
              'tags' => 'jazz', 'title' => 'Autumn', 'genre' => 'джаз')
    assert_nil last_song_params['lyrics'],
               'whitespace-only `lyrics` must be normalised to nil — Sonnet should still compose'
  end

  def test_omitted_lyrics_arg_persists_as_nil
    call_tool('theme' => 'про море', 'tags' => 'surf rock', 'title' => 'Sea',
              'genre' => 'рок')
    assert_nil last_song_params['lyrics']
  end

  # --- verbatim lyrics path (user-supplied text) ---

  def test_explicit_lyrics_arg_passes_through_unchanged
    call_tool('theme'  => 'про шефа',
              'lyrics' => "[Verse 1]\nLine one\nLine two\n[Chorus]\nHey hey",
              'tags'   => 'pop', 'title' => 'Chief', 'genre' => 'поп')
    p = last_song_params
    assert_match(/\[Verse 1\]/, p['lyrics'].to_s)
    assert_match(/\[Chorus\]/,  p['lyrics'].to_s)
    # Theme is still persisted in topic — handler will prefer params['lyrics']
    # over Sonnet composition (the `unless p['lyrics']` short-circuit), but
    # we still keep topic for downstream telemetry / agent_event summaries.
    assert_equal 'про шефа', p['topic']
  end

  # --- negative_tags (structured Suno negativeTags channel) ---

  def test_negative_tags_arg_persists_in_task_params
    call_tool('theme' => 'про море', 'tags' => 'surf rock',
              'title' => 'Surf', 'genre' => 'рок',
              'negative_tags' => 'female vocals, acoustic guitar')
    assert_equal 'female vocals, acoustic guitar',
                 last_song_params['negative_tags']
  end

  def test_omitted_negative_tags_persists_as_empty_string
    call_tool('theme' => 'про лето', 'tags' => 'pop',
              'title' => 'Summer', 'genre' => 'поп')
    # Empty string (not nil) so SunoClient#submit's `unless empty?` guard
    # cleanly skips the negativeTags POST field.
    assert_equal '', last_song_params['negative_tags']
  end

  # --- schema/registration ---

  def test_tool_schema_advertises_theme_parameter
    schema = @tool.parameters
    assert schema.key?('theme'), '`theme` parameter must be registered'
    assert_match(/тема\/идея|theme/i, schema['theme'][:description].to_s,
                 'theme description must explain its purpose')
  end

  def test_lyrics_param_documents_leave_empty_by_default
    desc = @tool.parameters['lyrics'][:description].to_s
    assert_match(/оставляй пустым|по умолчанию|optional/i, desc,
                 'lyrics description must instruct agent to leave empty by default')
  end

  def test_lyrics_and_chorus_are_optional_in_both_provider_schemas
    %w[anthropic openai].each do |provider|
      definitions = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: provider)
      schema = if provider == 'anthropic'
        definitions.find { |item| item[:name] == 'compose_song' }[:input_schema]
      else
        definitions.find { |item| item.dig(:function, :name) == 'compose_song' }.dig(:function, :parameters)
      end
      assert_includes schema[:required], 'vocal_timing'
      refute schema[:properties].key?('score_cover')
      refute schema[:properties].key?('midi_mix')
      %w[lyrics chorus instrumental music_requirements short_form style_weight variety weirdness_constraint vocal_gender midi_bars midi_bpm].each do |key|
        assert schema[:properties].key?(key)
        refute_includes schema[:required], key
      end
    end
  end

  def test_only_explicit_short_form_changes_the_fresh_vocal_brief
    [{}, { 'short_form' => 'true' }, { 'short_form' => true, 'instrumental' => true },
     { 'short_form' => true, 'lyrics' => 'One line' }].each do |args|
      receipt = call_tool(args.merge('theme' => 'Harvest', 'genre' => 'панк'))
      refute BackgroundTask.find(receipt.task_id).params_hash.key?('short_form')
    end
    receipt = call_tool('theme' => 'Station jingle', 'short_form' => true)
    assert_equal true, BackgroundTask.find(receipt.task_id).params_hash.fetch('short_form')
  end

  def test_preserves_exact_chorus_original_brief_and_same_topic_context
    request = 'Напиши трек в ре дорийском. Припев: Подожди меня!'
    rows = [
      { id: 3, thread: 41, msg: 'source' },
      { id: 4, thread: 42, msg: 'other topic' },
      { id: 7, thread: 41, msg: 'after this request' }
    ]
    call_tool({ 'chorus' => 'Подожди меня!', 'music_requirements' => 'D Dorian; D E F G A B C' },
      forum_thread_id: 41, context: { request_text: request, message_id: 6, image_prompt_context: rows.to_json })
    params = last_song_params
    assert_nil params['lyrics']
    assert_equal 'Подожди меня!', params['chorus']
    assert_equal 'D Dorian; D E F G A B C', params['music_requirements']
    assert_equal request, params['request']
    assert_equal ['source'], JSON.parse(params['prompt_context']).map { |row| row['msg'] }
  end

  def test_harness_uses_declared_song_fields_without_keyword_repairs_or_presets
    tool = Agent::ToolRegistry.find('compose_song')
    text = "Это не хэви металл, а какой-то пауэр металл. С женским вокалом.\nStyle: secret"
    ctx = { chat_id: CHAT, user: @user, harness: true, request_text: text }
    args = { 'genre' => 'power metal', 'negative_tags' => 'heavy metal', 'vocal_gender' => 'm',
             'vocal_timing' => 'standard', 'music_requirements' => 'power metal, 127 BPM', 'model' => 'V6' }
    task = BackgroundTask.find(tool.handler.call(args, ctx).task_id)
    assert_equal ['power metal', 'heavy metal', 'power metal, 127 BPM', 'V6', { 'vocal_gender' => 'm' }],
                 task.params_hash.values_at('genre', 'negative_tags', 'music_requirements', 'model', 'controls')
    assert task.params_hash['harness']
    assert task.params_hash['explicit_style']
    assert_match(/MIDI/, tool.handler.call(args.merge('midi_bars' => ['4/4 4 D3'], 'midi_bpm' => 80), ctx))
    assert_match(/дубль|песню/, tool.handler.call(args.merge('vocal_timing' => 'fixed_backing'), ctx))
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
  end

  def test_harness_rejects_conflicting_take_and_preserves_replied_lyrics
    song = { title: 'На мосту', lyrics: "[Verse] На мосту", submit_model: 'V6_1', tags: 'dry drums',
      delivery_receipt: [{ message_id: 31 }, { message_id: 32 }],
      delivery_result: [{ audio_id: 'first' }, { audio_id: 'second' }] }
    BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done',
      external_id: 'song', params: song.to_json)
    [31, 32].each do |id|
      Message.create!(chat_id: CHAT, role: 'bot', body: 'song', message_id: id, bg_task_external_id: 'song')
    end
    ctx = { harness: true, reply_to_message_id: 32, request_text: 'Сохрани музыку и текст, нужен глубокий мужской голос' }
    args = { 'performance_only' => true, 'vocal_timing' => 'fixed_backing', 'vocal_gender' => 'm' }
    assert_match(/не совпадает/, call_tool(args.merge('revision_source_message_id' => 31), context: ctx))
    refute BackgroundTask.pending.exists?
    assert_equal 'queued', call_tool(args, context: ctx).action_status
    saved = last_song_params
    assert_equal({ 'task_id' => 'song', 'audio_id' => 'second' }, saved['cover_source'])
    assert_equal [song[:lyrics], song[:tags], song[:title], 'V6_1', true],
                 saved.values_at('prior_lyrics', 'source_style', 'title', 'model', 'performance_only')
    assert_equal({ 'vocal_gender' => 'm' }, saved['controls'])
  end

  def test_voice_revision_uses_only_the_selected_take_and_preserves_its_music
    song = { title: 'На мосту', lyrics: "[Verse]\nНа мосту", artist: 'Референс', genre: 'арт-рок',
      tags: 'art rock, clipped drums, stylophone', submit_model: 'V6_1', max_mode: true,
      controls: { style_weight: 0.9, weirdness_constraint: 0.2, variety: 0, vocal_gender: 'f' },
      delivery_receipt: [{ message_id: 31 }, { message_id: 32 }],
      delivery_result: [{ audio_id: 'first' }, { audio_id: 'second' }] }
    source = BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done',
      external_id: 'song', params: song.to_json)
    [31, 32, 33].each do |id|
      Message.create!(chat_id: CHAT, role: 'bot', body: 'song', message_id: id, bg_task_external_id: 'song')
    end
    ctx = { reply_to_message_id: 32, request_text: 'Сохрани музыку и текст, нужен глубокий мужской голос' }
    args = { 'performance_only' => true, 'vocal_timing' => 'fixed_backing', 'weirdness_constraint' => 0 }
    result = call_tool(args.merge('revision_source_message_id' => 31), context: ctx)
    assert_equal 'queued', result.action_status
    saved = last_song_params
    assert_equal({ 'task_id' => 'song', 'audio_id' => 'second' }, saved['cover_source'])
    assert_equal ['На мосту', 'Референс', 'арт-рок', 'V6_1', song[:tags], song[:lyrics], true],
      saved.values_at('title', 'artist', 'genre', 'model', 'source_style', 'prior_lyrics', 'performance_only')
    assert_equal [0.9, 0, 0, 'm'], saved['controls'].values_at('style_weight', 'weirdness_constraint', 'variety', 'vocal_gender')
    refute saved['max_mode']
    refute saved['score_cover']
    refute saved['midi']
    refute saved['lyrics']

    call_tool(args.merge('vocal_timing' => 'standard'), context: ctx.merge(request_text: 'Измени аранжировку'))
    refute last_song_params['cover_source']
    assert_equal 'На мосту', last_song_params['title']
    call_tool(args.merge('performance_only' => false), context: ctx.merge(
      request_text: 'Сохрани музыку, измени первую строку и придумай новое название'))
    assert_equal 'second', last_song_params.dig('cover_source', 'audio_id')
    refute last_song_params['performance_only']
    assert_nil last_song_params['title']
    assert_equal 'failed', call_tool(args, context: ctx.merge(reply_to_message_id: 33)).action_status
    source.update!(params: song.merge(midi_mix: true).to_json)
    assert_equal 'failed', call_tool(args, context: ctx).action_status
    assert_equal 4, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
  end

  def test_revision_loads_the_replied_song_lyrics_in_the_same_topic
    source = BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done',
      external_id: 'prior-song', params: { lyrics: '[Verse] Original', forum_thread_id: 41 }.to_json)
    Message.create!(chat_id: CHAT, role: 'bot', body: 'audio', message_id: 10,
      bg_task_external_id: source.external_id, message_thread_id: 41)
    Message.create!(chat_id: CHAT, role: 'bot', body: '[Verse] Original', message_id: 11,
      reply_to_message_id: 10, message_thread_id: 41)

    call_tool({ 'revision_feedback' => 'Исправь рифму', 'lyrics' => 'Unrequested rewrite', 'chorus' => 'Originál' },
      forum_thread_id: 41, context: { reply_to_message_id: 11 })
    assert_equal '[Verse] Original', last_song_params['prior_lyrics']
    assert_equal 'Исправь рифму', last_song_params['revision_feedback']
    assert_nil last_song_params['lyrics']
    assert_nil last_song_params['chorus']

    call_tool({ 'performance_only' => true, 'revision_feedback' => 'Выдуманное ударение' },
      forum_thread_id: 41, context: { reply_to_message_id: 11, request_text: 'Проверь ударения' })
    assert_equal 'Проверь ударения', last_song_params['revision_feedback']
    assert last_song_params['performance_only']
    result = call_tool({ 'revision_feedback' => 'Исправь рифму', 'revision_source_message_id' => 11 },
      forum_thread_id: 42)
    assert_equal 'failed', result.action_status
    assert_equal 3, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
    call_tool({ 'revision_feedback' => 'Сократи и переведи', 'short_form' => true, 'revision_language_change' => true },
      forum_thread_id: 41, context: { reply_to_message_id: 11 })
    assert_equal [true, true], last_song_params.values_at('short_form', 'revision_language_change')
    ['Original', 'New line'].each do |chorus|
      call_tool({ 'revision_feedback' => 'Поменяй припев', 'chorus' => chorus },
        forum_thread_id: 41, context: { reply_to_message_id: 11, request_text: 'Поменяй припев на «New line»' })
      assert_equal chorus, last_song_params['chorus']
    end
  end
  def test_general_topic_can_only_reuse_lyrics_and_context_from_general
    ctx = { chat_id: CHAT, forum_chat: true, forum_thread_id: nil }
    [nil, 41].each_with_index do |topic, index|
      task = BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done',
        external_id: "song-#{index}", params: { lyrics: "Lyrics #{index}", forum_thread_id: topic }.to_json)
      Message.create!(chat_id: CHAT, role: 'bot', body: 'audio', message_id: index + 10,
        bg_task_external_id: task.external_id, message_thread_id: topic)
    end
    assert_equal 'Lyrics 0', SunoSongBrief.source_song(ctx, 10)['lyrics']
    assert_nil SunoSongBrief.source_song(ctx, 11)
    assert_equal 'Lyrics 1', SunoSongBrief.source_song(ctx.merge(forum_chat: false), 11)['lyrics']
    rows = [{ id: 10, msg: 'general' }, { id: 11, thread: 41, msg: 'other' }]
    assert_equal [10], JSON.parse(SunoSongBrief.context_snapshot(ctx.merge(image_prompt_context: rows.to_json))).map { |r| r['id'] }
  end

  def test_confirmed_revision_resolves_receipt_and_keeps_lyrics_once
    song = { lyrics: "Synthetic original\nSecond line", origin_message_id: 10 }
    BackgroundTask.create!(chat_id: CHAT, task_type: 'suno_generate', status: 'done', params: song.to_json)
    rows = [[10, 'user', nil, 'Сочини песню'], [11, 'bot', 10, 'Готовлю песню'],
            [20, 'user', 11, 'Хочется мажора'], [21, 'bot', 20, Agent::SongRevision::OFFER]]
    rows.each do |id, role, parent, body|
      Message.create!(chat_id: CHAT, message_id: id, reply_to_message_id: parent, role: role, body: body,
                      user_uid: role == 'user' ? @user.uid : nil, message_thread_id: parent)
    end
    ctx = { chat_id: CHAT, user: @user, message_id: 22, reply_to_message_id: 11 }
    assert_nil Agent::SongRevision.lookup(ctx, 'Хочется мажора')
    assert Agent::SongRevision.lookup(ctx, 'Хочется мажора', offer_only: true)
    assert Agent::SongRevision.lookup(ctx, 'Сделай новую версию, тот же текст, но веселее')
    ctx[:reply_to_message_id] = 21
    assert_nil Agent::SongRevision.lookup(ctx.merge(user: OpenStruct.new(uid: 888)), 'запускай')
    assert_nil Agent::SongRevision.lookup(ctx.merge(forum_chat: true), 'запускай')
    assert_nil Agent::SongRevision.lookup(ctx, 'не запускай')
    revision = Agent::SongRevision.lookup(ctx, 'запускай')
    assert_equal 'Хочется мажора', revision.fetch(:request)
    2.times do |n|
      call_tool({ 'lyrics' => 'Invented', 'instrumental' => true }, context: ctx.merge(message_id: 22+n, song_revision: revision))
    end
    assert_equal song[:lyrics], last_song_params['lyrics']
    assert_equal false, last_song_params['instrumental']
    assert_equal 2, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
  end

  def test_model_arg_persists_and_blank_means_default
    call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'V5_5' })
    assert_equal 'V5_5', last_song_params['model']
    call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => '  ' })
    assert_nil last_song_params['model'], 'blank model → nil → SunoClient default at submit'
  end

  # The model is optional (never forced on the agent) and its enum comes from
  # settings at definition time.
  def test_model_param_is_optional_with_enum_from_settings
    Settings.singleton_class.send(:alias_method, :__suno_schema, :suno) if Settings.respond_to?(:suno)
    Settings.singleton_class.send(:define_method, :suno) { { 'model' => 'V6_1_WILD', 'models' => %w[V6_1_WILD V6_1 V6_WILD V6 V5_5] } }
    defn = Agent::ToolRegistry.definitions_for(user_role: 'member', api_type: 'anthropic')
                              .find { |d| d[:name] == 'compose_song' }
    refute_includes defn[:input_schema][:required], 'model'
    refute_includes defn[:input_schema][:required], 'max_mode'
    assert_equal 'boolean', defn[:input_schema][:properties]['max_mode'][:type]
    assert_equal %w[V6_1_WILD V6_1 V6_WILD V6 V5_5], defn[:input_schema][:properties]['model'][:enum]
  ensure
    if Settings.singleton_class.method_defined?(:__suno_schema)
      Settings.singleton_class.send(:alias_method, :suno, :__suno_schema)
      Settings.singleton_class.send(:remove_method, :__suno_schema)
    else
      Settings.singleton_class.send(:remove_method, :suno) rescue nil
    end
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

  # Review #1: an unavailable model ("на v5" — V5 exists at Suno but isn't in
  # suno.models) must be refused in the tool, while the agent can still fix
  # it, instead of being silently swapped for the default at submit.
  def test_unavailable_model_is_refused_with_allowed_list_and_no_task
    result = call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'V5' })
    assert_kind_of String, result
    assert_match(/"V5" нет/, result)
    assert_match(/V6_WILD, V6, V5_5/, result)
    assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
  end

  def test_max_mode_rejects_legacy_model_before_queueing
    error = call_tool('model' => 'V5_5', 'max_mode' => true)
    assert_match(/Max Mode.*V5_5/, error)
    assert_empty BackgroundTask.where(chat_id: CHAT)
  end

  def test_model_is_stored_as_the_exact_enum_value
    call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'v5_5' })
    assert_equal 'V5_5', last_song_params['model']
  end

  def test_enqueue_returns_task_bound_action_evidence
    result = call_tool({ 'theme' => 'про море', 'title' => 'Море' })
    task = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').last
    assert_instance_of Agent::ToolResult, result
    assert_equal 'compose_song', result.action
    assert_equal task.id, result.task_id
    assert_equal 'suno_generate', result.task_type
    assert_equal 'queued', result.action_status
    assert_equal 'queued', result.phase
    assert_equal 'pending', result.delivery
  end

  def test_rate_limit_does_not_create_a_lossy_scheduled_song
    with_rate_limited_suno do
      result = call_tool({ 'theme' => 'про море', 'title' => 'Море', 'model' => 'V5_5', 'instrumental' => true })
      refute result.deferred?
      assert_equal 'failed', result.action_status
      assert_match(/Повтори полный запрос/, result.user_text)
      assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_generate').count
    end
  end
end
