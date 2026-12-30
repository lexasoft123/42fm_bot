require_relative 'test_helper'
require 'yaml'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

# Stub Settings for SunoClient — it reads api_url/api_key/model at init.
unless Settings.respond_to?(:suno)
  Settings.singleton_class.send(:define_method, :suno) {
    { 'api_url' => 'https://api.sunoapi.org', 'api_key' => 'test-key', 'model' => 'V5' }
  }
end

require_relative '../lib/suno_client'
require_relative '../lib/task_runner' # submit_error must match its error regexes

# Tests for the three new SunoClient submit methods. We don't hit the
# network — HTTParty.post is stubbed to return a canned 200 response.
class SunoClientTest < Minitest::Test
  class FakeResponse
    def initialize(code:, body:); @code = code; @body = body; end
    attr_reader :code
    def body; @body.is_a?(String) ? @body : @body.to_json; end
    def parsed_response; @body.is_a?(String) ? JSON.parse(@body) : @body; end
  end

  def with_stubbed_post(captured: [], code: 200, body: { 'data' => { 'taskId' => 'fake-task-1' } })
    HTTParty.singleton_class.send(:alias_method, :__post, :post)
    HTTParty.singleton_class.send(:define_method, :post) do |url, opts|
      captured << { url: url, body: JSON.parse(opts[:body]), headers: opts[:headers] }
      FakeResponse.new(code: code, body: body)
    end
    yield
  ensure
    HTTParty.singleton_class.send(:alias_method, :post, :__post)
    HTTParty.singleton_class.send(:remove_method, :__post)
  end

  def test_custom_music_controls_preserve_zero_and_omit_instrumental_gender
    captured = []
    controls = { 'vocal_gender' => 'm', 'style_weight' => 0.9, 'weirdness_constraint' => 0, 'variety' => 0 }
    with_stubbed_post(captured: captured) do
      [false, true].each do |instrumental|
        SunoClient.new.submit(title: 'Music', lyrics: 'Song', tags: 'rock', controls: controls, instrumental: instrumental)
      end
    end
    body = captured.first[:body]
    assert_equal [true, 'm', 0.9, 0, 0], body.values_at('customMode', 'vocalGender', 'styleWeight',
                                                       'weirdnessConstraint', 'variety')
    refute captured.last[:body].key?('vocalGender')
  end

  def test_midi_score_is_bounded_and_preserves_meter_changes_accidentals_and_repeats
    score = { 'midi_bpm' => 96, 'midi_bars' => ['5/4 3+2 D3,F3,A3,C4 | D4 E4 F4 A4 C5',
                                                '7/8 2+2+3 G2,B2,D3'] * 2 }
    bytes = SunoMidi.render(score)
    assert_equal "MThd\x00\x00\x00\x06".b, bytes.byteslice(0, 8)
    assert_equal bytes.bytesize - 22, bytes.byteslice(18, 4).unpack1('N')
    assert_equal 2, bytes.scan("\xff\x58\x04\x05\x02".b).size
    assert_equal 2, bytes.scan("\xff\x58\x04\x07\x03".b).size
    assert_equal 2, bytes.scan([144, 53, 72].pack('C*')).size
    assert_equal SunoMidi.render(score.merge('midi_bars' => ['3/4 3 Eb4'])),
                 SunoMidi.render(score.merge('midi_bars' => ['3/4 3 D#4']))
    [[], ['3/4 3 -'], ['4/4 2+2 X4'], ['3/4 3 C4 | E4'], ['3/4 3 C4'] * 65].each do |bars|
      assert_raises(ArgumentError) { SunoMidi.render(score.merge('midi_bars' => bars)) }
    end
  end

  def test_midi_timed_notes_rests_and_tempo_changes
    bars = ['4/4 2+2 - | C4:3/8 D4:1/8 -:1/2', '@80 3/4 3 - | -:3/4',
            '3/4 3 D3,F3,A3', '@120 4/4 4 C3']
    bytes = SunoMidi.render('midi_bpm' => 120, 'midi_bars' => bars)
    assert_equal bytes, SunoMidi.render('midi_bpm' => 120, 'midi_bars' => bars.map { |bar| bar.delete_prefix('@') })
    # 720 ticks to C off (480 then 240), 240 to D off, 960 silent ticks.
    assert_includes bytes, [0x81, 0x70, 129, 60, 0, 0, 145, 62, 86,
                            0x81, 0x70, 129, 62, 0, 0, 137, 37, 0, 0x87, 0x40, 255, 81].pack('C*')
    assert_equal [500_000, 750_000, 500_000], bytes.scan(/\xff\x51\x03(...)/mn).map { |v| ("\0" + v.first).unpack1('N') }
    assert_includes bytes, [255, 88, 4, 3, 2, 24, 8, 0x8b, 0x20, 255, 88].pack('C*')
    ['@10 4/4 4 D4', '@401 4/4 4 D4', '4/4 4 - | E4:1/7', '4/4 4 - | C4:1/0',
     '3/4 3 D3 | E4:1/1', '4/4 4 - | C4:1/2 -:1/4', '4/4 4 - | -:1/1'].each do |bar|
      assert_raises(ArgumentError, bar) { SunoMidi.render('midi_bpm' => 120, 'midi_bars' => [bar]) }
    end
  end

  def test_midi_errors_identify_the_bar_and_invalid_duration_or_chord
    score = { 'midi_bpm' => 120, 'midi_bars' => ['4/4 4 C3', '3/4 3 - | C4:3/4 D4:1/4'] }
    error = assert_raises(ArgumentError) { SunoMidi.render(score) }
    assert_match(%r{Такт 2.*1/1 вместо 3/4}, error.message)
    score['midi_bars'][1] = '3/4 3 Dm'
    error = assert_raises(ArgumentError) { SunoMidi.render(score) }
    assert_match(/Такт 2.*ноты с октавами/, error.message)
    score['midi_bars'][1] = '3/4 1 D3,F3,A3'
    error = assert_raises(ArgumentError) { SunoMidi.render(score) }
    assert_match(%r{Такт 2.*3/4 3}, error.message)
  end

  def test_subbeat_rest_stops_click_and_melody_together
    bytes = SunoMidi.render('midi_bpm' => 120, 'midi_bars' => ['1/4 1 - | C4:1/8 -:1/8'])
    assert bytes.end_with?([0x81, 0x70, 129, 60, 0, 0, 137, 37, 0, 0x81, 0x70, 255, 47, 0].pack('C*'))
  end

  def test_guide_render_keeps_tempo_meter_rest_and_dotted_duration
    score = { 'midi_bpm' => 120, 'midi_bars' => ['3/4 3 - | C4:3/8 -:3/8', '@80 4/4 4 D3', '@120 4/4 4 F3'] }
    render = SunoMidi.performance(score)
    assert_equal [0, 1.5, 4.5], render[:bars]
    assert_equal 6.5, render[:duration]
    assert_includes render[:notes], [0, 0.75, 1, 60, 86]
    refute render[:notes].any? { |time, length, *| time < 1.5 && time + length > 0.75 }
    assert_raises(ArgumentError) { SunoMidi.performance(score.merge('midi_bars' => ['@20 16/2 16 G3'] * 8)) }
    long = score.merge('midi_bars' => ['3/4 3 G3'] * 100)
    assert_raises(ArgumentError) { SunoMidi.render(long) }
    assert_equal 150, SunoMidi.performance(long)[:duration]
  end

  def test_score_requires_effective_meter_tempo_and_explicit_duration_changes
    score = { 'midi_bpm' => 120, 'midi_bars' => ['@120 4/4 4 C3'] * 4 }
    %w[meter_change tempo_change note_lengths].each do |kind|
      assert_raises(ArgumentError) { SunoMidi.performance(score, 'vocal_timing' => kind) }
    end
    brief = { 'vocal_timing' => 'meter_change', 'music_requirements' => '4/4 120 BPM then 3/4 at 80 BPM', 'score_bars' => 4 }
    score['midi_bars'] = ['4/4 4 C3'] * 4
    score['midi_bars'][-1] = '@80 2/4 2 C3'
    assert_raises(ArgumentError) { SunoMidi.performance(score, brief) }
    score['midi_bars'][-1] = '@80 3/4 3 C3 | E4:1/4 G4:1/2'
    assert_in_delta 8.25, SunoMidi.performance(score, brief)[:duration], 0.001
    assert_raises(ArgumentError) { SunoMidi.performance(score, brief.merge('score_bars' => 3)) }
    assert_raises(ArgumentError) { SunoMidi.performance(score, 'vocal_timing' => 'note_lengths', 'music_requirements' => '1/8') }
    assert_raises(ArgumentError) { SunoMidi.performance(score, brief.merge('music_requirements' => '4/4 to 3/4 with 1/8 and 1/16')) }
    score['midi_bars'][-1] = '@180 4/4 4 C3 | E4:3/8 G4:1/8 A4:1/2'
    assert_raises(ArgumentError) { SunoMidi.performance(score, 'music_requirements' => 'ritenuto') }
    assert SunoMidi.performance(score, 'vocal_timing' => 'tempo_change', 'music_requirements' => '4/4, dotted quarter (3/8)')
    rests = { 'vocal_timing' => 'note_lengths', 'music_requirements' => '4/4, 3/8 dotted quarter, 1/8 rest, 1/2 note' }
    assert_raises(ArgumentError) { SunoMidi.performance(score, rests) }
    score['midi_bars'][-1] = '4/4 4 C3 | E4:3/8 -:1/8 A4:1/2'
    assert SunoMidi.performance(score, rests)
    assert_in_delta 6, SunoMidi.performance('midi_bpm' => 180, 'midi_bars' => ['3/4 3 E3'] * 6)[:duration], 0.001
  end

  def test_guide_audio_upload_and_cover_preserve_lyrics_and_voice
    captured = []
    client = SunoClient.new
    url = 'https://tempfile.redpandaai.co/audio/a.mp3'
    with_stubbed_post(captured: captured, body: { 'success' => true, 'data' => { 'downloadUrl' => url } }) do
      assert_equal url, client.upload_backing('mp3')
      assert_equal 'data:audio/mpeg;base64,bXAz', captured.last[:body]['base64Data']
    end
    with_stubbed_post(captured: captured) do
      client.cover_audio(upload_url: url, style: 'pop', title: 'Moon', prompt: 'Луна', custom_mode: true,
                         vocal_gender: 'f', guide_controls: {})
      body = captured.last[:body]
      assert_equal [true, false, 'Луна', 'Луна', 'f', 1.0, 0.15, 0.1],
        body.values_at('customMode', 'instrumental', 'lyrics', 'prompt', 'vocalGender', 'audioWeight', 'styleWeight', 'weirdnessConstraint')
      refute body.key?('midiUrls')
    end
  end

  def test_midi_upload_then_non_custom_generation_omits_custom_options
    captured = []
    url = 'https://tempfile.redpandaai.co/midi/ex.mid'
    upload = { 'success' => true, 'data' => { 'downloadUrl' => url } }
    config = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__))['suno']
    with_suno_settings(config) do
      client = SunoClient.new
      with_stubbed_post(captured: captured, body: upload) do
        assert_equal url, client.upload_midi('midi_bpm' => 96, 'midi_bars' => ['5/4 3+2 D3,F3,A3,C4'])
      end
      with_stubbed_post(code: 413, body: { 'msg' => 'do not echo this response' }) do
        error = assert_raises(RuntimeError) { client.upload_midi('midi_bpm' => 96, 'midi_bars' => ['4/4 4 D3']) }
        assert TaskRunner.permanent_error?(error)
        refute_includes error.message, 'echo'
      end
      assert_equal 'https://sunoapiorg.redpandaai.co/api/file-base64-upload', captured.first[:url]
      assert Base64.strict_decode64(captured.first[:body]['base64Data'].split(',').last).start_with?('MThd')
      with_stubbed_post(captured: captured) do
        [false, true].each do |instrumental|
          client.submit(title: 'Ignored', lyrics: 'Original lyrics', tags: 'rock', model: 'V6_1',
                        negative_tags: 'choir', midi_url: url, instrumental: instrumental)
          body = captured.last[:body]
          assert_equal [false, [url], 'V6_1'], body.values_at('customMode', 'midiUrls', 'model')
          assert_empty body.keys & %w[negativeTags title styleWeight vocalGender variety maxMode weirdnessConstraint]
          assert_includes body['prompt'], 'choir'
          assert_equal !instrumental, body.key?('lyrics')
          assert_equal 'Original lyrics', body['lyrics'] unless instrumental
        end
        assert_raises(ArgumentError) do
          client.submit(title: 't', lyrics: '', tags: 's', model: 'V6_1', midi_url: url, max_mode: true)
        end
      end
    end
  end

  def test_add_vocals_posts_to_correct_endpoint_with_required_fields
    captured = []
    task_id = with_stubbed_post(captured: captured) do
      SunoClient.new.add_vocals(
        upload_url: 'https://example.com/in.mp3',
        prompt: 'sad song', title: 'Sad', style: 'jazz, melancholic',
        negative_tags: 'aggressive', vocal_gender: 'f'
      )
    end
    assert_equal 'fake-task-1', task_id
    req = captured.last
    assert_match %r{/api/v1/generate/add-vocals\z}, req[:url]
    assert_equal 'https://example.com/in.mp3', req[:body]['uploadUrl']
    assert_equal 'sad song', req[:body]['prompt']
    assert_equal 'Sad', req[:body]['title']
    assert_equal 'jazz, melancholic', req[:body]['style']
    assert_equal 'aggressive', req[:body]['negativeTags']
    assert_equal 'f', req[:body]['vocalGender']
    assert_equal 'V5', req[:body]['model']
    assert_equal 'https://example.com/noop', req[:body]['callBackUrl']
  end

  def test_add_vocals_sends_explicit_lyrics_without_the_legacy_prompt
    captured = []
    lyrics = "[Chorus]\nWir spielen weiter."
    with_stubbed_post(captured: captured) do
      SunoClient.new.add_vocals(upload_url: 'https://example.com/in.mp3', title: 'Test',
                                style: 'German vocals', lyrics: lyrics, prompt: 'an English brief')
    end
    assert_equal lyrics, captured.last[:body]['lyrics']
    refute captured.last[:body].key?('prompt')
  end

  # submit() accepts `negative_tags` for the structured Suno `negativeTags`
  # field. Negatives must flow only through this channel — TAGS_PROMPT
  # explicitly forbids inlining "no X / without Y" inside the positive
  # `tags`/`style` string, which Suno would parse as positive descriptors.
  def test_submit_includes_negative_tags_when_provided
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.submit(title: 'Test', lyrics: '[Verse]\nfoo',
                            tags: 'rock, anthemic',
                            negative_tags: 'female vocals, acoustic guitar')
    end
    req = captured.last
    assert_match %r{/api/v1/generate\z}, req[:url]
    assert_equal 'female vocals, acoustic guitar', req[:body]['negativeTags']
  end

  def test_submit_omits_negative_tags_when_empty
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.submit(title: 'Test', lyrics: '[Verse]\nfoo', tags: 'rock')
    end
    refute_includes captured.last[:body].keys, 'negativeTags',
                    'negativeTags must be dropped from the POST body when empty'
  end

  def test_generate_instrumental_sends_style_without_lyrics
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.submit(title: 'Dorian', lyrics: 'should never be sent',
                            tags: 'instrumental, D Dorian, jazz', instrumental: true)
    end
    body = captured.last[:body]
    assert_equal true, body['customMode']
    assert_equal true, body['instrumental']
    assert_equal 'instrumental, D Dorian, jazz', body['style']
    refute body.key?('prompt')
    refute body.key?('lyrics')
  end

  # Custom mode (literal-lyrics path): user gave verbatim text → Suno sings
  # it as-is. Caller is responsible for choosing custom_mode=true; SunoClient
  # is a thin pass-through.
  def test_cover_audio_custom_mode_true_passes_prompt_as_lyrics
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.cover_audio(
        upload_url: 'https://example.com/in.mp3',
        style: 'synthwave', title: 'Retro',
        prompt: "[Verse 1]\nNeon nights\nFading lights",
        custom_mode: true
      )
    end
    req = captured.last
    assert_match %r{/api/v1/generate/upload-cover\z}, req[:url]
    assert_equal true,  req[:body]['customMode']
    assert_equal false, req[:body]['instrumental']
    assert_equal 'synthwave', req[:body]['style']
    assert_equal 'Retro', req[:body]['title']
    assert_match(/\[Verse 1\]/, req[:body]['prompt'])
    assert_equal req[:body]['prompt'], req[:body]['lyrics']
  end

  def test_cover_audio_uses_selected_take_and_preserves_controls
    captured = []
    controls = { 'style_weight' => 0.85, 'weirdness_constraint' => 0.25, 'variety' => 0 }
    config = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__))['suno']
    with_suno_settings(config) do
      with_stubbed_post(captured: captured) do
        SunoClient.new.cover_audio(task_id: 'song', audio_id: 'take-2', model: 'V6_1', custom_mode: true,
                                   style: 'art rock', title: 'Шутки', prompt: 'Какие уж тут шутки',
                                   vocal_gender: 'm', negative_tags: 'whispers', guide_controls: controls)
      end
    end
    assert_equal 1, captured.size
    assert_match %r{/api/v1/generate/upload-cover\z}, captured.first[:url]
    body = captured.first[:body]
    refute body.key?('uploadUrl')
    refute body.key?('maxMode')
    assert_equal ['song', 'take-2', 'V6_1', true, 'Какие уж тут шутки', 'm', 'whispers'],
                 body.values_at('taskId', 'audioId', 'model', 'customMode', 'lyrics', 'vocalGender', 'negativeTags')
    assert_equal [1.0, 0.85, 0.25, 0], body.values_at('audioWeight', 'styleWeight', 'weirdnessConstraint', 'variety')
  end

  def test_cover_audio_rejects_missing_or_ambiguous_source_before_post
    captured = []
    source = { task_id: 'song', audio_id: 'take-2' }
    with_stubbed_post(captured: captured) do
      [{}, { upload_url: ' ' }, { task_id: 'song' }, { audio_id: 'take-2' }, source.merge(audio_id: ' '),
       source.merge(upload_url: 'https://example.com/in.mp3'), source.merge(custom_mode: false),
       source.merge(guide_controls: { 'audio_weight' => 2 })].each do |args|
        assert_raises(SunoClient::UnsupportedOptions) do
          SunoClient.new.cover_audio(style: 'rock', title: 'Moon', prompt: 'Луна', custom_mode: true, **args)
        end
      end
    end
    assert_empty captured
  end

  # Auto mode (topic path): user gave a theme but no actual lyrics → Suno
  # auto-generates fresh lyrics from the topic. The bug this guards: agent
  # used to pass style descriptions in `prompt` with hardcoded customMode=true,
  # so Suno literally sang "Hungarian prog-rock 80s" as the chorus. Now the
  # tool→handler path picks customMode=false for topic input.
  def test_cover_audio_custom_mode_false_passes_prompt_as_topic
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.cover_audio(
        upload_url: 'https://example.com/in.mp3',
        style: 'synthwave', title: 'Retro',
        prompt: 'про ночной город', custom_mode: false
      )
    end
    assert_equal false, captured.last[:body]['customMode']
    assert_equal 'про ночной город', captured.last[:body]['prompt']
    refute captured.last[:body].key?('lyrics')
  end

  # Instrumental cover: `instrumental: true` skips vocals regardless of mode;
  # pre-existing regression guard for the "переделай чтоб был минус" path.
  def test_cover_audio_passes_instrumental_true_to_api
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.cover_audio(
        upload_url: 'https://example.com/in.mp3',
        style: 'instrumental, ambient', title: 'Minus',
        prompt: 'ambient instrumental', custom_mode: false,
        instrumental: true
      )
    end
    assert_equal true, captured.last[:body]['instrumental']
  end

  # vocal_gender is meaningless when there's no vocal; drop it to avoid
  # confusing Suno's pipeline.
  def test_cover_audio_omits_vocal_gender_when_instrumental
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.cover_audio(
        upload_url: 'https://example.com/in.mp3',
        style: 'instrumental', title: 'Minus',
        prompt: 'mood ambient', custom_mode: false,
        instrumental: true, vocal_gender: 'm'
      )
    end
    refute captured.last[:body].key?('vocalGender'),
           'vocalGender must not be sent when instrumental=true'
  end

  def test_cover_art_posts_with_just_task_id
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.cover_art(suno_task_id: 'sun-task-XYZ')
    end
    req = captured.last
    assert_match %r{/api/v1/suno/cover/generate\z}, req[:url]
    assert_equal 'sun-task-XYZ', req[:body]['taskId']
    assert_equal 'https://example.com/noop', req[:body]['callBackUrl']
  end

  # add-vocals documents negativeTags as REQUIRED (unlike generate /
  # upload-cover); prod submits without it came back HTTP 200 with no taskId.
  def test_add_vocals_defaults_blank_negative_tags_to_an_instrumental_exclusion
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.add_vocals(
        upload_url: 'https://example.com/in.mp3',
        prompt: 'x', title: 'x', style: 'x', negative_tags: '   '
      )
    end
    assert_includes captured.last[:body].keys, 'negativeTags',
                    'negativeTags is required by add-vocals and must always be sent'
    assert_equal 'instrumental only', captured.last[:body]['negativeTags']
  end

  def test_cover_audio_omits_negative_tags_when_empty
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.cover_audio(
        upload_url: 'https://example.com/in.mp3',
        style: 'synthwave', title: 'Retro',
        prompt: 'theme', custom_mode: false
      )
    end
    refute_includes captured.last[:body].keys, 'negativeTags',
                    'negativeTags must be dropped from cover_audio POST body when empty'
  end

  def test_add_vocals_omits_vocal_gender_when_nil
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.add_vocals(
        upload_url: 'https://example.com/in.mp3',
        prompt: 'x', title: 'x', style: 'x'
      )
    end
    refute_includes captured.last[:body].keys, 'vocalGender'
  end

  def test_post_raises_on_non_200
    err = assert_raises(RuntimeError) do
      with_stubbed_post(code: 500, body: 'oops') do
        SunoClient.new.cover_art(suno_task_id: 'x')
      end
    end
    assert_equal 500, err.code
    assert_match(/Suno .* failed: 500/, err.message)
  end

  def test_post_raises_when_task_id_missing
    err = assert_raises(RuntimeError) do
      with_stubbed_post(body: { 'data' => {} }) do
        SunoClient.new.cover_art(suno_task_id: 'x')
      end
    end
    assert_match(/No taskId/, err.message)
  end

  def with_stubbed_get(captured: [], code: 200, body: {})
    HTTParty.singleton_class.send(:alias_method, :__get, :get)
    HTTParty.singleton_class.send(:define_method, :get) do |url, opts|
      captured << { url: url, query: opts[:query] }
      FakeResponse.new(code: code, body: body)
    end
    yield
  ensure
    HTTParty.singleton_class.send(:alias_method, :get, :__get)
    HTTParty.singleton_class.send(:remove_method, :__get)
  end

  def test_poll_cover_art_once_uses_dedicated_cover_endpoint
    captured = []
    with_stubbed_get(captured: captured, body: { 'data' => { 'successFlag' => 2 } }) do
      SunoClient.new.poll_cover_art_once('any-id')
    end
    assert_match %r{/api/v1/suno/cover/record-info\z}, captured.last[:url],
                 'cover-art uses /api/v1/suno/cover/record-info, not /api/v1/generate/record-info'
    assert_equal 'any-id', captured.last[:query][:taskId]
  end

  def test_poll_cover_art_once_extracts_image_urls_on_success_flag_1
    images = ['https://cdn/cover-1.png', 'https://cdn/cover-2.png']
    body = { 'data' => { 'successFlag' => 1,
                         'response' => { 'images' => images } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_cover_art_once('any-id') }
    assert_kind_of Array, result
    assert_equal 2, result.size
    assert_equal images.first, result.first[:image_url]
  end

  def test_poll_cover_art_once_returns_pending_when_in_progress
    # successFlag=2, no images yet, no error fields — still working.
    body = { 'data' => { 'successFlag' => 2, 'response' => nil,
                         'errorCode' => nil, 'errorMessage' => nil } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_cover_art_once('any-id') }
    assert_equal :pending, result
  end

  # Failure with detail: poll_* methods return { failed: true, error: '...' }
  # so the handler can thread the Suno-reported reason into the agent_event
  # summary. Bare `:failed` symbol is reserved for paths with no detail.

  def test_poll_cover_art_once_returns_failure_hash_with_detail_on_error_code
    body = { 'data' => { 'successFlag' => 2, 'response' => nil,
                         'errorCode' => 405, 'errorMessage' => 'rate limited' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_cover_art_once('any-id') }
    assert_kind_of Hash, result
    assert_equal true, result[:failed]
    assert_match(/405/,         result[:error])
    assert_match(/rate limited/, result[:error])
  end

  def test_poll_cover_art_once_returns_failure_hash_with_detail_on_error_message_only
    body = { 'data' => { 'successFlag' => 2, 'response' => nil,
                         'errorCode' => 0, 'errorMessage' => 'sensitive content' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_cover_art_once('any-id') }
    assert_equal true, result[:failed]
    assert_match(/sensitive content/, result[:error])
  end

  def test_poll_cover_art_once_treats_zero_errorcode_as_not_an_error
    body = { 'data' => { 'successFlag' => 2, 'response' => nil,
                         'errorCode' => 0, 'errorMessage' => '' } }
    assert_equal :pending,
                 with_stubbed_get(body: body) { SunoClient.new.poll_cover_art_once('any-id') }
  end

  # poll_once (song endpoint): mirror of cover-art error-field handling.
  # Suno can leave status='PENDING' for minutes while errorCode/errorMessage
  # already report a permanent rejection (e.g. uploaded audio matched a
  # copyrighted work — error 413). Detect early instead of polling out.

  def test_poll_once_returns_pending_for_unknown_status_with_no_error
    body = { 'data' => { 'status' => 'PENDING',
                         'errorCode' => nil, 'errorMessage' => nil } }
    assert_equal :pending,
                 with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
  end

  def test_poll_once_returns_failure_hash_with_detail_when_pending_status_carries_error_code
    body = { 'data' => { 'status' => 'PENDING',
                         'errorCode' => 413,
                         'errorMessage' => 'Uploaded audio matches existing work of art' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_equal true, result[:failed]
    # Real prod failure mode: copyright reject. The detail must reach the
    # agent so it can suggest the user pick a different source rather than
    # blind-retry.
    assert_match(/413/,                                       result[:error])
    assert_match(/Uploaded audio matches existing work of art/, result[:error])
  end

  def test_poll_once_returns_failure_hash_with_detail_when_pending_status_carries_error_message_only
    body = { 'data' => { 'status' => 'PENDING',
                         'errorCode' => 0, 'errorMessage' => 'copyright violation' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_equal true, result[:failed]
    assert_match(/copyright violation/, result[:error])
  end

  # SENSITIVE_WORD_ERROR is a permanent reject. Suno's status is the
  # categorical bucket; the actual `errorMessage` carries the actionable
  # reason. Always prefer it when present.
  def test_poll_once_sensitive_word_error_prefers_actual_error_message
    # Real-world prod failure: "kuban" in tags read as artist name. The
    # agent must see the actionable reason ("change tags"), not a
    # hardcoded "rephrase theme" line that misdirects the next iteration.
    body = { 'data' => { 'status' => 'SENSITIVE_WORD_ERROR',
                         'errorCode' => 0,
                         'errorMessage' => "Your tags contain artist name kuban - we don't reference specific artists on Our, please change your tags and try again." } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_equal true, result[:failed]
    assert_match(/artist name kuban/, result[:error],
                 'must surface the actual Suno errorMessage so the agent fixes tags, not theme')
    assert_match(/change your tags/,  result[:error])
    refute_match(/нужна переформулировка темы/, result[:error],
                 'static fallback string must not override real Suno message')
  end

  # Fallback: when Suno gives no errorMessage (status only), use the
  # static line as last resort so the agent at least knows it's a
  # content flag rather than a network hiccup.
  def test_poll_once_sensitive_word_error_falls_back_to_static_line_when_no_message
    body = { 'data' => { 'status' => 'SENSITIVE_WORD_ERROR' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_equal true, result[:failed]
    assert_match(/SENSITIVE_WORD_ERROR|чувствительн/, result[:error])
  end

  # SECURITY: Suno's errorMessage on certain 4xx paths can echo the input
  # URL back. For cover_audio/add_vocals that URL is the Telegram file URL
  # containing the bot token (`api.telegram.org/file/bot<id>:<token>/...`).
  # The detail flows into agent_event summary (DB-persisted, LLM-context),
  # so a leaked token has wide blast radius. format_suno_error must strip
  # URLs before composing.
  def test_poll_once_redacts_urls_in_error_detail_to_protect_bot_token
    body = { 'data' => { 'status' => 'PENDING', 'errorCode' => 400,
                         'errorMessage' => 'Failed to fetch https://api.telegram.org/file/bot1234:SECRETTOKEN/file.mp3 — bad gateway' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_equal true, result[:failed]
    refute_match(/SECRETTOKEN/,                  result[:error], 'must not leak bot token')
    refute_match(%r{https?://api\.telegram\.org}, result[:error], 'must redact Telegram URL')
    assert_match(/<url-redacted>/,               result[:error])
    assert_match(/bad gateway/,                   result[:error], 'non-URL context must remain so the agent can still reason')
  end

  def test_poll_once_treats_zero_errorcode_and_empty_message_as_not_an_error
    body = { 'data' => { 'status' => 'PENDING',
                         'errorCode' => 0, 'errorMessage' => '' } }
    assert_equal :pending,
                 with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
  end

  # --- WAV-convert endpoints ---

  def test_convert_to_wav_posts_taskid_and_audioid
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.convert_to_wav(task_id: 'task-1', audio_id: 'audio-1')
    end
    req = captured.last
    assert_match %r{/api/v1/wav/generate\z}, req[:url]
    assert_equal 'task-1',  req[:body]['taskId']
    assert_equal 'audio-1', req[:body]['audioId']
    assert_equal 'https://example.com/noop', req[:body]['callBackUrl']
  end

  def test_poll_wav_once_returns_url_on_success
    body = { 'data' => { 'successFlag' => 'SUCCESS',
                         'response' => { 'audioWavUrl' => 'https://cdn/song.wav' } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_wav_once('any-id') }
    assert_kind_of Hash, result
    assert_equal 'https://cdn/song.wav', result[:wav_url]
  end

  def test_poll_wav_once_returns_pending_for_pending_flag
    body = { 'data' => { 'successFlag' => 'PENDING' } }
    assert_equal :pending,
                 with_stubbed_get(body: body) { SunoClient.new.poll_wav_once('any-id') }
  end

  def test_poll_wav_once_returns_failure_hash_with_detail_on_failed_flag
    %w[CREATE_TASK_FAILED GENERATE_WAV_FAILED CALLBACK_EXCEPTION].each do |flag|
      body = { 'data' => { 'successFlag' => flag, 'errorCode' => 500, 'errorMessage' => 'boom' } }
      result = with_stubbed_get(body: body) { SunoClient.new.poll_wav_once('any-id') }
      assert_equal true, result[:failed], "expected failure hash for flag=#{flag}, got #{result.inspect}"
      assert_match(/boom|500/, result[:error], "expected error detail for flag=#{flag}")
    end
  end

  # SUCCESS but empty url → :retry so the handler re-submits a fresh job.
  def test_poll_wav_once_returns_retry_when_success_url_missing
    body = { 'data' => { 'successFlag' => 'SUCCESS', 'response' => { 'audioWavUrl' => '' } } }
    assert_equal :retry,
                 with_stubbed_get(body: body) { SunoClient.new.poll_wav_once('any-id') }
  end

  def test_fetch_audio_ids_extracts_ids_from_record_info
    body = { 'data' => { 'response' => { 'sunoData' => [
      { 'id' => 'aud-1', 'audioUrl' => 'x' },
      { 'id' => 'aud-2', 'audioUrl' => 'y' },
    ] } } }
    assert_equal %w[aud-1 aud-2],
                 with_stubbed_get(body: body) { SunoClient.new.fetch_audio_ids('any-id') }
  end

  def test_fetch_audio_ids_preserves_missing_clip_positions
    body = { 'data' => { 'response' => { 'sunoData' => [{}, { 'id' => 'aud-2' }] } } }
    assert_equal [nil, 'aud-2'], with_stubbed_get(body: body) { SunoClient.new.fetch_audio_ids('any-id') }
  end

  def test_fetch_audio_ids_returns_empty_on_missing_data
    assert_equal [], with_stubbed_get(body: {}) { SunoClient.new.fetch_audio_ids('any-id') }
  end

  # Older responses can carry lyrics in the prompt field.
  def test_poll_once_extracts_lyrics_from_prompt_field
    body = { 'data' => { 'status' => 'SUCCESS',
                         'response' => { 'sunoData' => [
                           { 'audioUrl' => 'https://cdn/clip-1.mp3',
                             'title'    => 'Cover',
                             'duration' => 120,
                             'prompt'   => "[Verse 1]\nDoom doom dada doom\n[Chorus]\nLa la la" },
                         ] } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_kind_of Array, result
    assert_equal 1, result.size
    assert_equal "[Verse 1]\nDoom doom dada doom\n[Chorus]\nLa la la", result.first[:lyrics]
    assert_equal 'https://cdn/clip-1.mp3', result.first[:audio_url]
  end

  def test_poll_prefers_explicit_provider_lyrics_to_the_echoed_prompt
    clip = { 'audioUrl' => 'https://cdn/clip.mp3', 'prompt' => 'Sing in German',
             'lyrics' => "[Verse]\nWir spielen weiter." }
    body = { 'data' => { 'status' => 'SUCCESS', 'response' => { 'sunoData' => [clip] } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_equal clip['lyrics'], result.first[:lyrics]
  end
  # --- Vocal / stem separation ---

  def test_separate_vocals_with_audio_url_sends_only_audio_url
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.separate_vocals(type: 'separate_vocal', audio_url: 'https://example.com/in.mp3')
    end
    req = captured.last
    assert_match %r{/api/v1/vocal-removal/generate\z}, req[:url]
    assert_equal 'separate_vocal', req[:body]['type']
    assert_equal 'https://example.com/in.mp3', req[:body]['audioUrl']
    refute_includes req[:body].keys, 'taskId',  'audioUrl and taskId/audioId are mutually exclusive'
    refute_includes req[:body].keys, 'audioId', 'audioUrl and taskId/audioId are mutually exclusive'
    refute_includes req[:body].keys, 'stemName'
    assert_equal 'https://example.com/noop', req[:body]['callBackUrl']
  end

  def test_separate_vocals_with_suno_clip_sends_task_and_audio_id
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.separate_vocals(type: 'split_stem', task_id: 'task-1', audio_id: 'aud-1')
    end
    body = captured.last[:body]
    assert_equal 'split_stem', body['type']
    assert_equal 'task-1', body['taskId']
    assert_equal 'aud-1',  body['audioId']
    refute_includes body.keys, 'audioUrl'
  end

  def test_separate_vocals_advanced_sends_stem_name_other_types_do_not
    captured = []
    with_stubbed_post(captured: captured) do
      SunoClient.new.separate_vocals(type: 'split_stem_advanced', audio_url: 'https://x/a.mp3', stem_name: 'Drum Kit')
      SunoClient.new.separate_vocals(type: 'separate_vocal', audio_url: 'https://x/a.mp3', stem_name: 'Drum Kit')
    end
    assert_equal 'Drum Kit', captured[0][:body]['stemName']
    refute_includes captured[1][:body].keys, 'stemName', 'stemName only applies to split_stem_advanced'
  end

  def test_separate_vocals_rejects_unknown_type_and_missing_source
    assert_raises(ArgumentError) { SunoClient.new.separate_vocals(type: 'karaoke', audio_url: 'https://x/a.mp3') }
    assert_raises(ArgumentError) { SunoClient.new.separate_vocals(type: 'separate_vocal', task_id: 't') }
  end

  def test_poll_separation_once_uses_vocal_removal_endpoint
    captured = []
    with_stubbed_get(captured: captured, body: { 'data' => { 'successFlag' => 'PENDING' } }) do
      assert_equal :pending, SunoClient.new.poll_separation_once('sep-1')
    end
    assert_match %r{/api/v1/vocal-removal/record-info\z}, captured.last[:url]
    assert_equal 'sep-1', captured.last[:query][:taskId]
  end

  def test_poll_separation_once_separate_vocal_returns_vocals_and_instrumental
    body = { 'data' => { 'successFlag' => 'SUCCESS', 'response' => {
      'vocalUrl' => 'https://cdn/v.mp3', 'instrumentalUrl' => 'https://cdn/i.mp3',
      'drumsUrl' => nil, 'originUrl' => 'https://cdn/src.mp3' } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_separation_once('sep-1') }
    assert_equal [{ name: 'Vocals', url: 'https://cdn/v.mp3' },
                  { name: 'Instrumental', url: 'https://cdn/i.mp3' }], result[:stems]
  end

  def test_poll_separation_once_split_stem_returns_every_present_stem_in_order
    response = SunoClient::STEM_FIELDS.keys.each_with_object({}) { |f, h| h[f] = "https://cdn/#{f}.mp3" }
    response['instrumentalUrl'] = nil # docs: null for split_stem
    body = { 'data' => { 'successFlag' => 'SUCCESS', 'response' => response } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_separation_once('sep-1') }
    assert_equal SunoClient::STEM_FIELDS.size - 1, result[:stems].size
    assert_equal 'Vocals', result[:stems].first[:name]
    refute(result[:stems].any? { |st| st[:name] == 'Instrumental' })
  end

  def test_poll_separation_once_falls_back_to_origin_data_skipping_source_track
    body = { 'data' => { 'successFlag' => 'SUCCESS', 'response' => {
      'originUrl' => 'https://cdn/src.mp3',
      'originData' => [
        { 'audio_url' => 'https://cdn/src.mp3', 'stem_type_group_name' => 'Original' },
        { 'audio_url' => 'https://cdn/drums.mp3', 'stem_type_group_name' => 'Drum Kit' },
      ] } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_separation_once('sep-1') }
    assert_equal [{ name: 'Drum Kit', url: 'https://cdn/drums.mp3' }], result[:stems]
  end

  def test_poll_separation_once_success_without_urls_is_a_failure_not_a_retry
    body = { 'data' => { 'successFlag' => 'SUCCESS', 'response' => { 'vocalUrl' => nil } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_separation_once('sep-1') }
    assert_equal true, result[:failed], 'a resubmit is billed again — never :retry on empty SUCCESS'
  end

  def test_poll_separation_once_failure_flags_return_redacted_detail
    %w[CREATE_TASK_FAILED GENERATE_AUDIO_FAILED CALLBACK_EXCEPTION].each do |flag|
      body = { 'data' => { 'successFlag' => flag, 'errorCode' => 400,
                           'errorMessage' => 'cannot fetch https://api.telegram.org/file/bot1:SECRET/a.mp3' } }
      result = with_stubbed_get(body: body) { SunoClient.new.poll_separation_once('sep-1') }
      assert_equal true, result[:failed], "flag=#{flag}"
      refute_match(/SECRET/, result[:error])
      assert_match(/cannot fetch/, result[:error])
    end
  end

  def test_poll_separation_once_failure_flag_without_message_names_the_flag
    body = { 'data' => { 'successFlag' => 'GENERATE_AUDIO_FAILED' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_separation_once('sep-1') }
    assert_match(/GENERATE_AUDIO_FAILED/, result[:error])
  end

  def test_poll_separation_once_callback_exception_with_stems_is_success
    body = { 'data' => { 'successFlag' => 'CALLBACK_EXCEPTION', 'response' => {
      'vocalUrl' => 'https://cdn/v.mp3', 'instrumentalUrl' => 'https://cdn/i.mp3' } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_separation_once('sep-1') }
    assert_equal 2, result[:stems].size, 'callback delivery failure to our placeholder URL is not a separation failure'
  end

  # --- Submit error messages: token-safe on BOTH branches ---

  TOKEN_URL = 'https://api.telegram.org/file/bot123:SECRETTOKEN/music/file_1.mp3'.freeze

  def test_post_non_200_redacts_urls_from_body
    err = assert_raises(RuntimeError) do
      with_stubbed_post(code: 400, body: "bad uploadUrl #{TOKEN_URL}") do
        SunoClient.new.separate_vocals(type: 'separate_vocal', audio_url: TOKEN_URL)
      end
    end
    refute_match(/SECRETTOKEN/, err.message)
    assert_match(/<url-redacted>/, err.message)
  end

  def test_post_200_without_task_id_surfaces_body_code_and_msg_redacted
    err = assert_raises(RuntimeError) do
      with_stubbed_post(body: { 'code' => 400, 'msg' => "negativeTags is required for #{TOKEN_URL}" }) do
        SunoClient.new.add_vocals(upload_url: TOKEN_URL, prompt: 'p', title: 't', style: 's')
      end
    end
    assert_match(/No taskId/, err.message)
    assert_equal 400, err.code
    assert_match(/negativeTags is required/, err.message)
    assert_match(/ 400 /, err.message)
    refute_match(/SECRETTOKEN/, err.message)
  end

  def test_submit_error_code_rendering_matches_task_runner_classification
    c = SunoClient.new
    permanent = TaskRunner::PERMANENT_ERROR_RE
    transient = TaskRunner::TRANSIENT_ERROR_RE
    [400, 401, 404, 413, 429].each do |code|
      assert_match permanent, c.send(:submit_error, '/p', code, '').message, "#{code} must classify as permanent"
      assert_match permanent, c.send(:submit_error, '/p', code, 'detail').message, "#{code} must classify as permanent"
    end
    [405, 430, 455].each do |code|
      msg = c.send(:submit_error, '/p', code, 'try later').message
      refute_match permanent, msg, "#{code} (rate/maintenance) must NOT classify as permanent"
      assert_match(/code=#{code}/, msg)
    end
    assert_match transient, c.send(:submit_error, '/p', 503, 'upstream down').message
    assert_match transient, c.send(:submit_error, '/p', 500, '').message
  end
  # GENERATE_AUDIO_FAILED / CREATE_TASK_FAILED are no longer a bare :retry —
  # the handler decides by task type, and needs Suno's reason to report it.
  def test_poll_once_generation_failure_returns_hash_with_reason
    %w[CREATE_TASK_FAILED GENERATE_AUDIO_FAILED].each do |status|
      body = { 'data' => { 'status' => status, 'errorCode' => 500,
                           'errorMessage' => "cannot read #{TOKEN_URL}" } }
      result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
      assert_equal true, result[:generation_failed], "status=#{status}"
      assert_nil result[:failed], 'generation failure is not the permanent :failed shape'
      assert_match(/cannot read/, result[:error])
      refute_match(/SECRETTOKEN/, result[:error])
    end
  end

  def test_poll_once_generation_failure_without_message_names_status
    body = { 'data' => { 'status' => 'GENERATE_AUDIO_FAILED' } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_match(/GENERATE_AUDIO_FAILED/, result[:error])
  end

  # :retry is reserved for SUCCESS without clips — a different glitch.
  def test_poll_once_success_without_clips_is_retry
    body = { 'data' => { 'status' => 'SUCCESS', 'response' => { 'sunoData' => [] } } }
    assert_equal :retry, with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
  end
  # --- Model selection and Max Mode ---

  def with_suno_settings(hash)
    Settings.singleton_class.send(:alias_method, :__suno_models_test, :suno)
    Settings.singleton_class.send(:define_method, :suno) { hash }
    yield
  ensure
    Settings.singleton_class.send(:alias_method, :suno, :__suno_models_test) rescue nil
    Settings.singleton_class.send(:remove_method, :__suno_models_test) rescue nil
  end

  V6_SETTINGS = { 'api_url' => 'https://api.sunoapi.org', 'api_key' => 'k',
                  'model' => 'V6_WILD', 'models' => %w[V6_WILD V6 V5_5] }.freeze

  def test_committed_settings_default_to_v6_1_wild_and_keep_older_models
    suno = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__))['suno']
    assert_equal 'V6_1_WILD', suno['model']
    assert_includes suno['models'], 'V6_1_WILD'
    assert_includes suno['models'], 'V6_1'
    assert_includes suno['models'], 'V6_WILD'
    assert_includes suno['models'], 'V6'
    assert_includes suno['models'], 'V5_5', 'V5_5 stays selectable'
  end

  def test_missing_model_setting_falls_back_to_v6_1_wild
    captured = []
    with_suno_settings('api_url' => 'https://api.sunoapi.org', 'api_key' => 'k') do
      with_stubbed_post(captured: captured) { SunoClient.new.submit(title: 't', lyrics: 'l', tags: 'rock') }
    end
    assert_equal 'V6_1_WILD', captured.last[:body]['model']
  end

  def test_max_mode_is_opt_in_for_all_three_generation_endpoints
    captured = []
    config = YAML.load_file(File.expand_path('../config/settings.common.yml', __dir__))['suno']
    with_suno_settings(config) do
      with_stubbed_post(captured: captured) do
        client = SunoClient.new
        client.submit(title: 't', lyrics: 'l', tags: 'rock', max_mode: true)
        client.cover_audio(upload_url: 'https://x/a.mp3', title: 't', style: 's', prompt: 'p',
                           custom_mode: false, model: 'v6_1', max_mode: true)
        client.add_vocals(upload_url: 'https://x/a.mp3', title: 't', style: 's', lyrics: 'l',
                          model: 'V6_WILD', max_mode: true)
        client.submit(title: 't', lyrics: 'l', tags: 'rock', max_mode: 'true')
        assert_raises(SunoClient::UnsupportedMaxMode) do
          client.submit(title: 't', lyrics: 'l', tags: 'rock', model: 'V5_5', max_mode: true)
        end
      end
    end
    bodies = captured.map { |r| r[:body] }
    assert_equal %w[V6_1_WILD V6_1 V6_WILD V6_1_WILD], bodies.map { |body| body['model'] }
    assert_equal [true, false, nil], bodies.first(3).map { |body| body['customMode'] }
    assert bodies.first(3).all? { |body| body['maxMode'] == true }
    refute bodies.last.key?('maxMode')
  end

  def test_allowed_models_are_settings_list_plus_default
    with_suno_settings(V6_SETTINGS.merge('model' => 'V6', 'models' => %w[V6_WILD V5_5])) do
      assert_equal %w[V6_WILD V5_5 V6], SunoClient.allowed_models
    end
  end

  def test_per_request_model_is_sent_on_all_generation_submits
    captured = []
    with_suno_settings(V6_SETTINGS) do
      with_stubbed_post(captured: captured) do
        c = SunoClient.new
        c.submit(title: 't', lyrics: 'l', tags: 'rock', model: 'V5_5')
        c.add_vocals(upload_url: 'https://x/a.mp3', prompt: 'p', title: 't', style: 's', model: 'v6')
        c.cover_audio(upload_url: 'https://x/a.mp3', style: 's', title: 't', prompt: 'p', custom_mode: false, model: nil)
      end
    end
    assert captured.none? { |r| r[:body].key?('maxMode') }
    assert_equal %w[V5_5 V6 V6_WILD], captured.map { |r| r[:body]['model'] },
                 'explicit model (case-insensitive) is used; nil means the default'
  end

  def test_unknown_model_falls_back_to_default_without_raising
    captured = []
    with_suno_settings(V6_SETTINGS) do
      with_stubbed_post(captured: captured) { SunoClient.new.submit(title: 't', lyrics: 'l', tags: 'rock', model: 'V9_TURBO') }
    end
    assert_equal 'V6_WILD', captured.last[:body]['model']
  end

  def test_match_model_is_case_insensitive_and_nil_for_unknown
    with_suno_settings(V6_SETTINGS) do
      assert_equal 'V5_5', SunoClient.match_model('v5_5')
      assert_nil SunoClient.match_model('V5')
      assert_nil SunoClient.match_model('')
    end
  end

  def test_poll_once_captures_model_name
    body = { 'data' => { 'status' => 'SUCCESS', 'response' => { 'sunoData' => [
      { 'audioUrl' => 'https://cdn/1.mp3', 'title' => 'T', 'duration' => 100, 'prompt' => 'x', 'modelName' => 'chirp-v6-wild' },
    ] } } }
    result = with_stubbed_get(body: body) { SunoClient.new.poll_once('any-id') }
    assert_equal 'chirp-v6-wild', result.first[:model_name]
  end
end
