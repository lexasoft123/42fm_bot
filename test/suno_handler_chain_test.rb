require_relative 'test_helper'
require 'ostruct'
require 'tempfile'
require 'minitest/mock'
require 'telegram/bot'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)
require_relative '../lib/agent/tool_result'
require_relative '../lib/rate_limiter'
require_relative '../lib/media_download'
require_relative '../lib/chat_context'
require_relative '../lib/task_runner'
require_relative '../lib/task_handlers/agent_event_emitter'
require_relative '../lib/task_handlers/failure_notice_handler'
require_relative '../lib/gpt_master'
require_relative '../lib/suno_client'
require_relative '../lib/task_handlers/suno_handler'
require_relative '../lib/task_handlers/suno_cover_art_handler'

# Tests for the with_cover_art chaining logic in SunoTaskHandler#poll_and_deliver.
# We don't drive a full poll cycle — we exercise maybe_chain_cover_art directly
# since it carries the dedup, rate-limit, and chain-on-success rules.
class SunoHandlerChainTest < BotTest
  CHAT = -1234567890
  FULL_SONG = <<~LYRICS.strip.freeze
    [Verse 1]
    We left the town at dawn
    A stranger at the wheel
    The radio was on
    The air was cold as steel
    [Chorus]
    Turn up the sound
    Turn up the light
    Shake the ground
    All through the night
    [Verse 2]
    A mile before the coast
    We heard a signal fade
    Someone raised a toast
    To every song we played
  LYRICS

  def setup
    super
    LOGGER ||= Logger.new(IO::NULL) unless defined?(LOGGER)
    Settings.singleton_class.send(:define_method, :auth) {
      { 'rate_limits' => { 'suno' => { 'max' => 100, 'window_minutes' => 60 } } }
    } unless Settings.respond_to?(:auth)

    @handler = SunoTaskHandler.new
  end

  class DeliveryApi
    attr_reader :groups, :messages
    def initialize; @groups = []; @messages = []; end
    def sendMediaGroup(**kwargs)
      @groups << kwargs
      media = JSON.parse(kwargs[:media])
      { 'result' => media.each_index.map { |i| { 'message_id' => 9_000 + i,
        'message_thread_id' => kwargs[:message_thread_id] } } }
    end
    def sendMessage(**kwargs)
      @messages << kwargs
      { 'result' => { 'message_id' => 9_999 } }
    end
  end

  def make_song_task(with_cover_art:, external_id: 'sun-task-123', title: 'Тестовая', forum_thread_id: nil)
    BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      external_id: external_id,
      params: { title: title, with_cover_art: with_cover_art, forum_thread_id: forum_thread_id,
                user_uid: 1 }.to_json
    )
  end

  def test_literal_chords_and_accidentals_are_opaque_only_extra_tags_are_filtered
    required = 'D Dorian, 96 BPM, 5/4, solo female contralto, C, Am, F, G, C, i, IV, i, iv, V, i, C+, C°, C'
    style = @handler.send(:constrain_style, 'D major, 4/4, 125 BPM, male baritone, Rhodes, rhodes',
                          { 'music_requirements' => required }, instrumental: false)
    assert_equal "#{required}, Rhodes", style
    assert_equal '90 BPM, rock', @handler.send(:constrain_style, 'rock, 180bpm',
      { 'music_requirements' => '90 BPM' }, instrumental: false)
    assert_equal 'jazz', @handler.send(:constrain_style, 'jazz, female vocals',
      { 'controls' => { 'vocal_gender' => 'm' } }, instrumental: false)
    near_limit = 'A' * 998
    assert_equal near_limit, @handler.send(:constrain_style, 'jazz', { 'music_requirements' => near_limit },
                                          instrumental: false)
    assert_raises(RuntimeError) do
      @handler.send(:constrain_style, 'jazz', { 'music_requirements' => 'B' * 1001 }, instrumental: false)
    end
  end

  def test_reference_artist_and_api_controls_do_not_leak_into_style
    brief = {
      'artist' => 'Stevie Ray Vaughan',
      'music_requirements' => 'E minor, Stevie Ray Vaughan-style heavy string bends, E, Am, B7, E',
      'controls' => { 'vocal_gender' => 'm', 'style_weight' => 0.85, 'weirdness_constraint' => 0.25, 'variety' => 0 }
    }
    extra = 'Texas blues, STEVIE RAY VAUGHAN, wide vibrato, style_weight=0.85, weirdnessConstraint: 0.25, variety=0, vocal_gender=m'
    style = @handler.send(:constrain_style, extra, brief, instrumental: false)
    assert_equal 'E minor, heavy string bends, E, Am, B7, E, Texas blues, wide vibrato', style
    payload = @handler.send(:song_submission, brief.merge('tags' => style))
    assert_equal brief['controls'], payload[:controls]
    assert_equal 'Stevie Ray Vaughan', brief['artist']
    assert_equal 'E,Am,B7,E, wide vibrato', SunoArrangement.style(
      'wide vibrato, {"vocal_gender":"m","variety":0}', '"style_weight":0.85, E,Am,B7,E',
      instrumental: false, limit: 1000)
    assert_equal 'shimmering, shimmer', SunoArrangement.style('shimmering, M83-inspired shimmer', '',
      artist: 'M83', instrumental: false, limit: 1000)
  end

  def test_guide_handles_stress_marks_and_repeated_sections
    lyrics = "[Verse]\nМо́ре спит\nМоре спит"
    score = { 'midi_bars' => ['4/4 4 C3'] * 6, 'midi_cues' => ['2 Море', '5 Море'] }
    points = SunoGuide.cues(score, lyrics)
    assert_equal [[0, 1], [8, 4]], points
    assert_equal [[0, 0], [8, 3]], SunoGuide.cues(score.except('midi_cues'), lyrics)
  end

  def test_adjacent_phrases_do_not_reuse_the_same_syllable
    score = { 'midi_bars' => %w[a b], 'midi_cues' => ['1 Ла ла', '2 Ла ла'] }
    assert_equal [[0, 0], [4, 1]], SunoGuide.cues(score, "Ла ла\nЛа ла")
  end

  def test_score_cover_cue_starts_at_a_whole_word
    score = { 'midi_bars' => %w[a b c], 'midi_cues' => ['3 На'] }
    assert_equal [[0, 0], [6, 2]], SunoGuide.cues(score, "Страна\nНа реке")
    assert_raises(ArgumentError) { SunoGuide.cues(score, "Страна\nНад рекой") }
  end

  def test_in_flight_legacy_cover_retries_only_the_native_download
    task = make_song_task(with_cover_art: false)
    clips = %w[1 2].map { |id| { audio_url: "https://cdn/#{id}" } }
    task.update!(params: { midi_mix: true, delivery_result: clips }.to_json)
    api = DeliveryApi.new
    HTTParty.stub(:get, OpenStruct.new(code: 200, body: '')) do
      2.times { assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api) }
      item = BackgroundTask.find(task.id)
      assert item.params_hash['score_cover']
      refute item.params_hash.key?('midi_mix')
      assert_equal 2, item.retry_count
      assert_equal 'sun-task-123', item.external_id
      assert_equal :failed, @handler.call(item, api)
    end
    assert_empty api.groups
  end

  def test_directions_and_sung_responses
    lyrics = "[Verse]\n(whispered)\nЭй (да)\n[Chorus]\nСнег"
    assert_equal ['Эй (да)', 'Снег'], SunoGuide.sung_lines(lyrics)
    brief = { 'performance_only' => true, 'prior_lyrics' => lyrics }
    @handler.send(:validate_revision!, brief, 'Снег', "Эй (да)\n[Chorus]\nСне́г", 'Снег')
    assert_raises(RuntimeError) { @handler.send(:validate_revision!, brief, 'Снег', "Эй\n[Chorus]\nСнег", 'Снег') }
  end

  def test_dynamics_follow_sung_words_even_in_shared_bars
    phrases = ['До́', 'Ре', 'До']
    span = { 'first' => 2, 'last' => 3, 'from' => 'pp', 'to' => 'ff' }
    spans = SunoGuide.dynamics([span], phrases)
    score = { 'midi_bpm' => 120, 'midi_bars' => ['4/4 4 C3']*4, 'midi_cues' => ['2 До Ре', '3 До'],
              'midi_dynamics' => spans }
    guide = SunoGuide.prepare(score, phrases.join("\n"))
    assert_equal [[3,8,'pp','ff']], guide[:levels]
    [span.merge('from' => '120'), span.merge('last' => 4), span.merge('first' => 0)].each do |bad|
      assert_raises(ArgumentError) { SunoGuide.dynamics([bad], phrases) }
    end
    assert_raises(ArgumentError) { SunoGuide.dynamics([span,span], phrases) }
  end

  def test_score_retry_reuses_draft_and_can_group_short_lines
    task = make_song_task(with_cover_art: false, external_id: nil)
    style = "soul\nwith hidden affection"
    task.update!(params: { model: 'V6_1', explicit_style: true, music_requirements: style,
                          score_cover: true, vocal_timing: 'meter_change' }.to_json)
    calls = 0
    draft = lambda do |*args, **opts|
      calls += 1
      ["Тихо\nГромко", 'rock', 'Ночь']
    end
    response = { midi_bpm: 120, intro: [], phrases: [['3/4 3 D3'], []] }
    @handler.stub(:compose_lyrics_and_tags, draft) do
      @handler.stub(:song_composer_response, ->(*, **) { response.to_json }) do
        error = assert_raises(SunoTaskHandler::InvalidScore) { @handler.call(BackgroundTask.find(task.id), DeliveryApi.new) }
        refute TaskRunner.permanent_error?(error)
        current = BackgroundTask.find(task.id)
        assert_equal 1, current.params_hash['prompt_failures']
        refute current.params_hash['song_prepared']
        response[:phrases][0].concat(['4/4 4 D3'] * 3)
        SunoClient.stub(:new, Object.new) do
          SunoGuide.stub(:poll, ->(_) { :waiting }) { assert_equal :waiting, @handler.call(current, DeliveryApi.new) }
        end
      end
    end
    assert_equal 1, calls
    assert_equal style, BackgroundTask.find(task.id).params_hash['tags']
    assert_equal ['1 Тихо Громко'], BackgroundTask.find(task.id).params_hash.dig('midi', 'midi_cues')
  end

  def test_queue_does_not_spend_attempts_and_terminal_timeout_discards_urls
    task = make_song_task(with_cover_art: false, external_id: nil)
    task.update!(attempts: 42, max_attempts: 43, params: { score_cover: true, song_prepared: true,
      title: 'Moon', lyrics: 'Moon', midi: { midi_bars: ['4/4 4 C3']*4, midi_bpm: 120 } }.to_json)
    runner = TaskRunner.new(DeliveryApi.new)
    SunoClient.stub(:new, Object.new) do
      SunoGuide.stub(:poll, ->(_) { :waiting }) { runner.process_one(task.id) }
      assert_equal 42, task.reload.attempts
      assert_equal 'pending', task.status
      SunoGuide.stub(:poll, ->(_) { nil }) { runner.process_one(task.id) }
    end
    assert_equal 'failed', task.reload.status
  end

  def test_queued_guide_is_consumed_once
    gate = Concurrent::Event.new
    SunoGuide.poll(41) { gate.wait(5) }
    SunoGuide.poll(42) { 'reference' }
    assert_equal :waiting, SunoGuide.poll(42) { flunk }
    gate.set
    SunoGuide::JOBS.fetch(42).first.wait(2)
    assert_equal 'reference', SunoGuide.poll(42) { flunk }
    refute SunoGuide::JOBS.key?(42)
  ensure
    gate.set
    SunoGuide.poll(41) { flunk }
  end

  def test_composer_scores_finished_phrases_and_checkpoints_once_before_cover
    params = { 'title' => 'Снег', 'model' => 'V6_1', 'lyrics' => "[Verse]\nСнег идёт\n[Chorus]\nТихий снег\nТихий снег",
               'tags' => 'pop', 'score_cover' => true, 'vocal_timing' => 'meter_change' }
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, params: params.to_json)
    calls = []
    response = { midi_bpm: 120, dynamics: [{ first: 1, last: 1, from: 'p', to: 'ff' }], intro: ['4/4 4 A3'] * 4, phrases: [['3/4 3 C3'] * 4, ['@80 4/4 4 D3'] * 4, ['@120 4/4 4 E3'] * 4] }
    composer = lambda do |prompt, **opts|
      calls << opts[:purpose]
      assert_includes prompt, 'Тихий снег'
      assert_equal 3, opts.dig(:json_schema, :schema, :properties, 'phrases', :minItems)
      response.to_json
    end
    prepare = lambda do
      current = BackgroundTask.find(task.id)
      @handler.send(:prepare_song, current, current.params_hash, genre: 'pop', artist: '', title: 'Снег', instrumental: false)
    end
    @handler.stub(:song_composer_response, composer) do
      2.times { prepare.call }
    end
    assert_equal ['suno_score'], calls
    score = BackgroundTask.find(task.id).params_hash.fetch('midi')
    performance = SunoMidi.performance(score)
    assert_equal [[0, 8, 'p', 'ff']], score['midi_dynamics']
    assert_equal [[8, 14, 'p', 'ff']], SunoGuide.prepare(score, params['lyrics'])[:levels]
    assert_equal 34, performance[:duration]
    points = SunoGuide.cues(score, params['lyrics'])
    assert_equal [8, 14, 26], points.map { |_, index| performance[:bars][index] }

    BackgroundTask.find(task.id).update!(params: params.to_json)
    response[:phrases].pop
    @handler.stub(:song_composer_response, composer) { assert_raises(RuntimeError) { prepare.call } }
    refute BackgroundTask.find(task.id).params_hash['song_prepared']
  end

  def test_voice_revision_covers_one_provider_take_and_never_rebills_a_source_rejection
    missing_settings = !Settings.respond_to?(:suno)
    Settings.define_singleton_method(:suno) { {} } if missing_settings
    params = { title: 'Night train', prior_lyrics: FULL_SONG, performance_only: true, model: 'V6_1',
      controls: { vocal_gender: 'm', variety: 0 }, source_style: 'organ, snare',
      cover_source: { task_id: 'prior', audio_id: 'second' }, forum_thread_id: 7, prompt_context: '[]' }
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, params: params.to_json)
    calls = []
    client = Object.new
    client.define_singleton_method(:cover_audio) { |**kwargs| calls << kwargs; 'cover-task' }
    client.define_singleton_method(:poll_once) { |_| { generation_failed: true, error: 'expired' } }
    composer = lambda do |prompt, **|
      assert_includes prompt, '"source_style":"organ, snare"'
      "<lyrics>#{FULL_SONG}</lyrics><tags>organ, snare, deep clean male bass-baritone</tags>"
    end
    SunoClient.stub(:new, client) do
      @handler.stub(:song_composer_response, composer) do
        assert_equal :pending, @handler.call(task, DeliveryApi.new)
        assert_equal :failed, @handler.call(task.reload, DeliveryApi.new)
      end
    end
    assert_equal 1, calls.size
    assert_equal ['prior', 'second', 'Night train', FULL_SONG, 'm', 'V6_1', true],
      calls.first.values_at(:task_id, :audio_id, :title, :prompt, :vocal_gender, :model, :custom_mode)
    refute calls.first.key?(:upload_url)
    assert_includes calls.first[:style], 'deep clean male bass-baritone'
    assert_equal 0, calls.first.dig(:guide_controls, 'variety')
    assert_equal ['failure_notice'], BackgroundTask.where(parent_task_id: task.id).pluck(:task_type)
    assert_equal 'cover-task', task.reload.external_id
    assert_equal 'failed', task.status
  ensure
    Settings.singleton_class.send(:remove_method, :suno) if missing_settings
  end

  def test_score_cover_sends_original_bytes_and_never_resends_from_receipt
    params = { title: 'Тест', lyrics: 'Волна', tags: 'pop', model: 'V6_1', score_cover: true, controls: { vocal_gender: 'm' },
               midi: { midi_bpm: 120, midi_bars: ['4/4 4 C3'] * 4 }, forum_thread_id: 75 }
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, params: params.to_json)
    client = Object.new
    calls = []
    client.define_singleton_method(:upload_backing) { |bytes| calls << bytes; 'https://cdn/input' }
    client.define_singleton_method(:cover_audio) { |**kwargs| calls << kwargs; 'cover1' }
    client.define_singleton_method(:poll_once) { |_| [1,2].map { |i| { audio_url: "https://cdn/#{i}", duration: 12 + i, audio_id: i.to_s } } }
    api = DeliveryApi.new
    uploads = []
    api.define_singleton_method(:sendMediaGroup) do |**kwargs|
      uploads.concat([:audio0, :audio1].map { |key| File.binread(kwargs[key].local_path) })
      super(**kwargs)
    end
    run = -> { @handler.call(BackgroundTask.find(task.id), api) }
    responses = [nil, 'score']
    originals = ["ID3\x00\xff\x01".b, "ID3\xfe\x00\x02".b]
    download = lambda do |url, **options|
      assert options[:no_follow]
      OpenStruct.new(code: 200, headers: {}, body: originals.fetch(url[-1].to_i - 1))
    end
    SunoClient.stub(:new, client) do
      SunoGuide.stub(:poll, ->(_) { responses.shift }) do
        3.times { assert_equal :pending, run.call }
        assert_empty api.groups
      end
      HTTParty.stub(:get, download) do
        SunoGuide.stub(:poll, ->(*) { flunk 'processing after submission' }) do
          assert_equal :pending, run.call
          assert_equal :pending, run.call
          assert_equal :done, run.call
          assert_equal :done, run.call
        end
      end
    end
    assert_equal 1, api.groups.size
    assert_equal originals, uploads
    refute_includes api.groups.first[:media], 'коррекция'
    assert_equal 'score', calls.first
    assert_equal 2, calls.length
    assert_equal ['Волна', 'm', true], calls.last.values_at(:prompt, :vocal_gender, :custom_mode)
    assert_equal 75, api.groups.first[:message_thread_id]
    assert_equal [13,14], BackgroundTask.find(task.id).params_hash['delivery_result'].map { |clip| clip['duration'] }
    refute_includes BackgroundTask.find(task.id).params, 'https://'
  end

  def test_native_cover_retries_bad_downloads_without_touching_the_paid_job
    clips = %w[1 2].map { |id| { audio_url: "https://cdn/#{id}" } }
    task = make_polling_task('suno_generate', score_cover: true, delivery_result: clips)
    api = DeliveryApi.new
    good = OpenStruct.new(code: 200, headers: { 'content-length' => '5' }, body: "\xff\xfb123".b)
    second = [OpenStruct.new(code: 200, headers: {}, body: '<html>error</html>'),
              OpenStruct.new(code: 200, headers: { 'content-length' => '7' }, body: 'ID3abc'), good]
    get = ->(url, **) { url.end_with?('/1') ? good : second.shift }
    HTTParty.stub(:get, get) do
      2.times { assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api) }
      assert_empty api.groups
      assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api)
    end
    assert_equal 'suno-job-1', BackgroundTask.find(task.id).external_id
    assert_equal 1, api.groups.size
  end

  def test_incomplete_score_cover_does_not_send_partial_audio_or_rebill
    task = make_song_task(with_cover_art: false)
    task.update!(params: { score_cover: true, delivery_result: [{ audio_url: 'https://cdn/song' }] }.to_json)
    api = DeliveryApi.new
    assert_equal :failed, @handler.call(BackgroundTask.find(task.id), api)
    assert_empty api.groups
    item = BackgroundTask.find(task.id)
    assert_equal 'failed', item.status
    assert_equal 'sun-task-123', item.external_id
    refute_includes item.params, 'https://'
  end

  def test_midi_vocal_submission_keeps_exact_lyrics_and_validates_chorus_before_upload
    lyrics = "[Verse]\nБа́совый ключ\n[Chorus]\nС го́лоса в но́ту"
    score = { 'midi_bpm' => 120, 'midi_bars' => ['4/4 4 C3', '@80 4/4 4 G3'] }
    params = { model: 'V6_1', title: 'Ноты', tags: 'pop', lyrics: lyrics, midi: score, chorus: 'С го́лоса в но́ту' }
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, params: params.to_json)
    client = Object.new
    uploads = []
    submits = []
    client.define_singleton_method(:upload_midi) { |s| uploads << s; 'https://tempfile.redpandaai.co/midi/a.mid' }
    client.define_singleton_method(:submit) { |**kwargs| submits << kwargs; 'job1' }
    SunoClient.stub(:new, client) do
      assert_equal :pending, @handler.call(task, silent_api)
      invalid = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, params: params.merge(chorus: 'Пропущен').to_json)
      error = assert_raises(RuntimeError) { @handler.call(invalid, silent_api) }
      assert_match(/omitted requested chorus/, error.message)
    end
    assert_equal [score], uploads
    assert_equal 1, submits.size
    assert_equal lyrics, submits.first[:lyrics]
    assert submits.first[:midi_url]
  end

  def test_midi_upload_failure_precedes_paid_submit_and_reuses_prepared_score
    score = { 'midi_bpm' => 96, 'midi_bars' => ['5/4 3+2 D3,F3,A3,C4'] }
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { instrumental: true, model: 'V6_1', title: 'Steps', tags: 'jazz', midi: score }.to_json)
    client = Object.new
    uploads = []
    submits = []
    client.define_singleton_method(:upload_midi) do |value|
      uploads << value
      raise 'upload unavailable' if uploads.length == 1
      'https://tempfile.redpandaai.co/midi/test.mid'
    end
    client.define_singleton_method(:submit) { |**kwargs| submits << kwargs; 'job1' }
    SunoClient.stub(:new, client) do
      assert_raises(RuntimeError) { @handler.call(task, silent_api) }
      assert_empty submits
      task = BackgroundTask.find(task.id)
      assert task.params_hash['song_prepared']
      refute task.params_hash['submit_in_flight']
      assert_equal :pending, @handler.call(task, silent_api)
    end
    assert_equal [score, score], uploads
    assert_equal 1, submits.length
    assert submits.first[:midi_url]
    task = BackgroundTask.find(task.id)
    refute_includes task.params, 'redpandaai'
    assert_equal :failed, with_poll(generation_failed: true, error: 'source rejected') { @handler.call(task, silent_api) }
    assert_equal 'job1', task.reload.external_id
  end

  def test_grounded_song_checks_composed_lyrics_before_submission_and_reuses_checkpoint
    task = make_song_task(with_cover_art: false, external_id: nil)
    refs = [{ 'source' => 'https://radio.example/bio', 'quote' => 'hosts the station midnight show' },
            { 'source' => 'hindsight:host', 'quote' => 'restores tape decks' }]
    original_request = 'Sing about our host using the station bio and facts from the chat'
    task.update!(params: task.params_hash.merge('verified_sources' => refs, 'request' => 'Sing about our host',
      'verified_kind' => 'mixed', 'verified_request' => original_request, 'prompt_context' => '', 'genre' => 'rock',
      'model' => 'V6_1', 'max_mode' => true, 'negative_tags' => 'spoken word').to_json)
    task = BackgroundTask.find(task.id)
    approved_lyrics = FULL_SONG.sub('A stranger at the wheel', 'hosts the station midnight show and restores tape decks')
    unsupported_lyrics = FULL_SONG.sub('A stranger at the wheel', 'is an astronaut')
    songs = [unsupported_lyrics, approved_lyrics]
    submissions = []
    client = Object.new
    client.define_singleton_method(:submit) do |**payload|
      submissions << payload
      raise Net::OpenTimeout, 'connection did not open' if submissions.one?
      'accepted'
    end
    verified = []
    model = lambda do |messages, purpose:, **options|
      content = messages.first.fetch(:content)
      if purpose == 'suno_compose'
        assert_includes content, 'restores tape decks', 'the fact exists only in verified_sources'
        assert_includes content, original_request
        lyrics = songs.shift || flunk('recomposed on retry')
        outcome = GptMaster::CallOutcome.new(status: :ok, text: "<lyrics>#{lyrics}</lyrics><tags>rock</tags>")
        next Struct.new(:call_with_outcome).new(outcome)
      end

      assert_equal Agent::ReadDependencies::VERIFY, options.fetch(:system_prompt)
      verification = JSON.parse(content)
      assert_equal original_request, verification.fetch('request')
      assert_equal 'mixed', verification.fetch('kind')
      assert_equal refs.map { |ref| ref['source'] }, verification.fetch('source_spans').map { |span| span['source'] }
      args = verification.fetch('arguments').transform_keys(&:to_sym)
      verified << args
      answer = if args[:lyrics] == approved_lyrics
        { ready: true, citations: refs }
      else
        { ready: false, missing: 'The subject is not an astronaut.' }
      end
      Struct.new(:call).new(answer.to_json)
    end
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
      GptMaster.stub(:new, model) do
        SunoClient.stub(:new, client) do
          assert_raises(RuntimeError) { @handler.send(:compose_and_submit_generate, task, nil) }
          assert_empty submissions
          assert_equal :pending, @handler.send(:compose_and_submit_generate, BackgroundTask.find(task.id), nil)
          assert_equal :pending, @handler.send(:compose_and_submit_generate, BackgroundTask.find(task.id), nil)
        end
      end
    end
    assert_equal [unsupported_lyrics, approved_lyrics], verified.map { |payload| payload[:lyrics] }
    assert_equal ['Тестовая', approved_lyrics, 'rock', 'spoken word', false, 'V6_1', true],
                 submissions.first.values_at(:title, :lyrics, :tags, :negative_tags, :instrumental, :model, :max_mode)
    assert_equal verified.last, submissions.first
    assert_equal submissions.first, submissions.last
  end

  def test_harness_song_submits_the_selected_style_and_lyrics_without_reinterpretation
    params = { harness: true, model: 'V6_1', title: 'Title', lyrics: 'One short line',
               music_requirements: 'choir, solo, tempo change', explicit_style: true, controls: { vocal_gender: 'm' } }
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60, params: params.to_json)
    client = Object.new
    submits = []
    client.define_singleton_method(:submit) { |**payload| submits << payload; 'provider-id' }
    SunoClient.stub(:match_model, 'V6_1') do
      SunoClient.stub(:new, client) { assert_equal :pending, @handler.call(task, silent_api) }
    end
    assert_equal ['choir, solo, tempo change', 'One short line', 'V6_1'], submits.first.values_at(:tags, :lyrics, :model)
    refute BackgroundTask.find(task.id).params_hash['submit_in_flight']
  end

  def test_song_submission_timeout_never_resubmits_or_prompts_for_a_retry
    task = make_song_task(with_cover_art: false, external_id: nil, forum_thread_id: 35)
    task.update!(params: task.params_hash.merge('song_prepared' => true, 'lyrics' => 'A song', 'tags' => 'rock').to_json)
    submissions = []
    client = Object.new
    client.define_singleton_method(:submit) do |**payload|
      submissions << payload
      raise Net::ReadTimeout
    end

    api = DeliveryApi.new
    connection_errors = [Net::OpenTimeout.new('Telegram connection did not open')]
    api.define_singleton_method(:sendMessage) do |**payload|
      raise connection_errors.shift if connection_errors.any?

      super(**payload)
    end
    runner = TaskRunner.new(api)
    SunoClient.stub(:new, client) do
      2.times { runner.process_one(task.id) }

      notice = BackgroundTask.find_by!(task_type: 'failure_notice', parent_task_id: task.id)
      runner.process_one(notice.id)
      assert_equal 'pending', notice.reload.status
      assert_empty api.messages

      2.times { TaskRunner.new(api).process_one(notice.id) }
      assert_equal 'done', notice.reload.status
      assert_equal 'delivered', notice.delivery_status
      assert_equal notice.id, Agent::ErrorReporter.report_task_failure(task).id
    end

    failed = BackgroundTask.find(task.id)
    assert_equal 1, submissions.size
    assert_nil failed.external_id
    assert_equal 'unknown', failed.delivery_status
    assert_equal 'submit_outcome_unknown', failed.result_hash.fetch('error')
    assert_equal 1, BackgroundTask.where(task_type: 'failure_notice', parent_task_id: task.id).count
    assert_nil last_event
    assert_equal 1, api.messages.size
    assert_equal 35, api.messages.first.fetch(:message_thread_id)
    assert_includes api.messages.first.fetch(:text), 'Повторный запуск может списать кредиты'
    assert_equal api.messages.first.fetch(:text), Message.find_by!(chat_id: CHAT, message_id: 9_999).body
  end

  def test_song_stops_before_composing_if_a_verified_fact_is_gone
    task = make_song_task(with_cover_art: false, external_id: nil)
    fact = Knowledge.create!(chat_id: CHAT, topic: 'Radio host', content: 'Repairs tapes', deleted_at: Time.now)
    refs = [[fact.id, Digest::SHA256.hexdigest("#{fact.topic}\0#{fact.content}")]]
    task.update!(params: task.params_hash.merge('verified_fact_refs' => refs).to_json)
    api = DeliveryApi.new

    @handler.stub(:prepare_song, ->(*) { flunk 'composed using a removed fact' }) do
      SunoClient.stub(:new, -> { flunk 'paid job started' }) do
        assert_equal :failed, @handler.call(BackgroundTask.find(task.id), api)
      end
    end

    failed = BackgroundTask.find(task.id)
    assert_equal 'memory_sources_changed', failed.result_hash.fetch('error')
    notice = BackgroundTask.find_by!(task_type: 'failure_notice', parent_task_id: task.id)
    assert_equal notice.id, Agent::ErrorReporter.report_task_failure(failed).id
    assert_nil last_event
    assert_empty api.messages
    TaskRunner.new(api).process_one(notice.id)
    assert_equal 1, api.messages.size
    assert_includes api.messages.first.fetch(:text), 'Песня не запущена'
  end

  def test_song_rechecks_verified_facts_after_composition_before_submitting
    task = make_song_task(with_cover_art: false, external_id: nil)
    fact = Knowledge.create!(chat_id: CHAT, topic: 'Radio host', content: 'Repairs tapes')
    refs = [[fact.id, Digest::SHA256.hexdigest("#{fact.topic}\0#{fact.content}")]]
    task.update!(params: task.params_hash.merge('verified_fact_refs' => refs).to_json)
    submissions = []
    client = Object.new
    client.define_singleton_method(:submit) { |**payload| submissions << payload; 'job-id' }

    @handler.stub(:prepare_song, ->(*) { fact.update!(content: 'Repairs amplifiers') }) do
      SunoClient.stub(:new, client) do
        assert_equal :failed, @handler.call(BackgroundTask.find(task.id), DeliveryApi.new)
      end
    end

    assert_empty submissions
    assert_equal 'Repairs amplifiers', fact.reload.content
    assert_equal 'memory_sources_changed', BackgroundTask.find(task.id).result_hash.fetch('error')
  end

  def test_reloaded_song_with_a_submission_in_flight_does_not_submit
    task = make_song_task(with_cover_art: false, external_id: nil)
    task.update!(params: task.params_hash.merge('submit_in_flight' => true).to_json)

    SunoClient.stub(:new, -> { flunk 'resubmitted a song without an acceptance result' }) do
      assert_equal :failed, @handler.call(BackgroundTask.find(task.id), silent_api)
    end
    assert_equal 'submit_outcome_unknown', BackgroundTask.find(task.id).result_hash.fetch('error')
  end

  def test_chain_creates_cover_art_task_when_flag_true
    task = make_song_task(with_cover_art: true)
    @handler.send(:maybe_chain_cover_art, task, task.params_hash, 'Тестовая')

    chained = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_art').to_a
    assert_equal 1, chained.size
    assert_equal task.external_id, chained.first.params_hash['source_task_id']
    assert_equal 'Тестовая', chained.first.params_hash['source_title']
  end

  def test_forum_song_chain_inherits_topic_and_cover_delivery_uses_it
    task = make_song_task(with_cover_art: true, forum_thread_id: 73)
    @handler.send(:maybe_chain_cover_art, task, task.params_hash, 'Тестовая')
    chained = BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_art').last
    assert_equal 73, chained.params_hash['forum_thread_id']

    cover_handler = SunoCoverArtHandler.new
    cover_handler.define_singleton_method(:download_to_tempfile) do |*_args, **_kwargs|
      file = Tempfile.new(['cover_', '.png']); file.write('png'); file.rewind; file
    end
    cover_handler.send(:cache_suno_delivery_result, chained,
                       [{ image_url: 'https://cdn.example/cover.png' }])
    api = DeliveryApi.new
    assert_equal :pending, cover_handler.call(BackgroundTask.find(chained.id), api)
    assert_equal 73, api.groups.first[:message_thread_id]
  end

  def test_chain_skips_when_flag_false
    task = make_song_task(with_cover_art: false)
    @handler.send(:maybe_chain_cover_art, task, task.params_hash, 'Тестовая')
    assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_art').count
  end

  def test_chain_dedup_on_re_entry
    task = make_song_task(with_cover_art: true)
    @handler.send(:maybe_chain_cover_art, task, task.params_hash, 'Тестовая')
    @handler.send(:maybe_chain_cover_art, task, task.params_hash, 'Тестовая')
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_art').count,
                 'second call must not enqueue another cover-art row for the same source'
  end

  def test_chain_skips_when_external_id_missing
    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'x', with_cover_art: true }.to_json
    )
    @handler.send(:maybe_chain_cover_art, task, task.params_hash, 'x')
    assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_art').count
  end

  def test_chain_proceeds_even_when_rate_limit_would_say_exhausted
    # The chain bypasses the 'suno' bucket on purpose: the parent suno_generate
    # row is itself counted in the bucket, so under default settings
    # (max=1, window=20min) the bucket is *always* exhausted by the time we
    # get here. Gating on it would silently drop the cover-art that the user
    # was already promised.
    RateLimiter.singleton_class.send(:alias_method, :__exceeded, :exceeded?)
    RateLimiter.singleton_class.send(:define_method, :exceeded?) { |_, _| true }

    task = make_song_task(with_cover_art: true)
    @handler.send(:maybe_chain_cover_art, task, task.params_hash, 'Тестовая')
    assert_equal 1, BackgroundTask.where(chat_id: CHAT, task_type: 'suno_cover_art').count,
                 'chain must proceed regardless of bucket state'
  ensure
    RateLimiter.singleton_class.send(:alias_method, :exceeded?, :__exceeded)
    RateLimiter.singleton_class.send(:remove_method, :__exceeded)
  end

  def test_with_cover_art_param_persists_across_retry
    # Sanity that a 'retry' branch (clearing external_id) doesn't drop the flag.
    # We don't simulate the full retry — just confirm params_hash round-trips.
    task = make_song_task(with_cover_art: true)
    p = task.params_hash
    p['generation_retries'] = 1
    task.update!(external_id: nil, params: p.to_json)
    reloaded = BackgroundTask.find(task.id)
    assert_equal true, reloaded.params_hash['with_cover_art']
  end

  def test_song_delivery_receipt_survives_reentry_without_resend
    task = make_song_task(with_cover_art: false, title: 'Волна & <прибой>_1')
    task.update!(params: task.params_hash.merge('forum_thread_id' => 77).to_json)
    task = BackgroundTask.find(task.id)
    api = DeliveryApi.new
    @handler.define_singleton_method(:download_to_tempfile) do |_url, _name, **_|
      file = Tempfile.new(['song_', '.mp3']); file.write('audio'); file.rewind; file
    end
    clips = [{ audio_url: 'https://cdn.example/1.mp3', title: 'One' },
             { audio_url: 'https://cdn.example/2.mp3', title: 'Two' }]
    assert_equal :pending, @handler.send(:cache_suno_delivery_result, task, clips)
    assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api)
    assert_equal 1, api.groups.size
    assert_equal 77, api.groups.first[:message_thread_id]
    media = JSON.parse(api.groups.first.fetch(:media))
    assert_equal ['Волна & <прибой>_1'] * 2, media.map { |track| track['title'] }
    assert_equal 'HTML', media.first['parse_mode']
    assert_includes media.first['caption'], 'Волна &amp; &lt;прибой&gt;_1'
    checkpoint = BackgroundTask.find(task.id)
    assert_equal 'persisting_delivery', checkpoint.lifecycle_phase
    assert_equal 'delivered', checkpoint.delivery_status
    refute_includes checkpoint.params, 'https://cdn.example'

    assert_equal :done, @handler.call(checkpoint, api)
    assert_equal 1, api.groups.size
    assert_equal 2, Message.where(chat_id: CHAT, bg_task_external_id: task.external_id).count
    # A crash after persistence but before worker acknowledgement remains
    # idempotent: receipts are reconciled, never uploaded again.
    assert_equal :done, @handler.call(BackgroundTask.find(task.id), api)
    assert_equal 1, api.groups.size
    assert Message.where(chat_id: CHAT, bg_task_external_id: task.external_id)
                  .all? { |row| row.message_thread_id == 77 }
  end

  def test_song_missing_one_download_retries_across_cycles_cleans_files_and_never_partially_sends
    task = make_song_task(with_cover_art: false, forum_thread_id: 88)
    api = DeliveryApi.new
    paths = []
    @handler.define_singleton_method(:download_to_tempfile) do |url, _name, **_|
      next nil if url.include?('broken')
      file = Tempfile.new(['song_', '.mp3']); file.write('audio'); file.rewind
      paths << file.path
      file
    end
    @handler.send(:cache_suno_delivery_result, task,
      [{ audio_url: 'https://cdn/ok.mp3' }, { audio_url: 'https://cdn/broken.mp3' }])
    2.times { assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api) }
    assert_equal :failed, @handler.call(BackgroundTask.find(task.id), api)
    assert_empty api.groups
    assert paths.all? { |path| !File.exist?(path) }, 'every successful partial download must be unlinked'
    assert_equal 'song_download_failed', BackgroundTask.find(task.id).result_hash['error']
    assert_equal 88, api.messages.last[:message_thread_id]
  end

  def test_lyrics_send_is_checkpointed_persisted_and_never_duplicated
    lyrics = ("[Verse]\n" + ('Очень длинная строка без URL. ' * 120)).strip
    task = make_song_task(with_cover_art: false, forum_thread_id: 77)
    task.update!(params: task.params_hash.merge('lyrics' => lyrics).to_json)
    api = DeliveryApi.new
    @handler.define_singleton_method(:download_to_tempfile) do |_url, _name, **_|
      file = Tempfile.new(['song_', '.mp3']); file.write('audio'); file.rewind; file
    end
    clips = [{ audio_url: 'https://cdn.example/1.mp3', title: 'One', lyrics: lyrics }]

    assert_equal :pending, @handler.send(:cache_suno_delivery_result, task, clips)
    assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api) # audio accepted
    assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api) # audio persisted, lyrics accepted
    checkpoint = BackgroundTask.find(task.id)
    assert_equal 'persisting_delivery', checkpoint.lifecycle_phase
    assert_equal 1, api.messages.size
    assert_equal lyrics, api.messages.first[:text]
    assert_equal 77, api.messages.first[:message_thread_id]
    assert_equal :done, @handler.call(checkpoint, api) # lyrics persisted

    lyric_row = Message.find_by(chat_id: CHAT, message_id: 9_999)
    assert_equal lyrics, lyric_row.body
    assert_equal 9_000, lyric_row.reply_to_message_id
    assert_equal 77, lyric_row.message_thread_id
    assert_equal :done, @handler.call(BackgroundTask.find(task.id), api)
    assert_equal 1, api.groups.size
    assert_equal 1, api.messages.size
  end

  def test_lyrics_delivery_retry_stays_pending_not_terminal_failed
    task = make_song_task(with_cover_art: false)
    task.update!(params: task.params_hash.merge('lyrics' => 'Текст песни').to_json)
    api = DeliveryApi.new
    api.define_singleton_method(:sendMessage) do |**kwargs|
      @messages << kwargs
      { 'result' => { 'message_id' => 0 } }
    end
    @handler.define_singleton_method(:download_to_tempfile) do |_url, _name, **_|
      file = Tempfile.new(['song_', '.mp3']); file.write('audio'); file.rewind; file
    end

    task = BackgroundTask.find(task.id) # params_hash is memoized; use the persisted lyrics snapshot
    @handler.send(:cache_suno_delivery_result, task,
                  [{ audio_url: 'https://cdn.example/1.mp3', title: 'One' }])
    assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api) # audio accepted
    assert_equal :pending, @handler.call(BackgroundTask.find(task.id), api) # lyrics rejected, retry remains live

    retrying = BackgroundTask.find(task.id)
    assert_equal 'pending', retrying.status
    assert_equal 'retrying', retrying.lifecycle_phase
    assert_equal 'pending', retrying.delivery_status
    assert_equal 1, retrying.retry_count
  end

  def test_cached_terminal_song_resets_poll_attempt_budget_and_sanitizer_preserves_long_lyrics
    lyrics = 'Л' * 5_500
    task = make_song_task(with_cover_art: false)
    task.update!(attempts: 59)
    result = [{ audio_url: 'https://cdn.example/song.mp3', title: 'T', lyrics: lyrics,
                note: 'source https://cdn.example/secret.mp3 remains private' }]
    assert_equal :pending, @handler.send(:cache_suno_delivery_result, task, result)
    assert_equal 0, BackgroundTask.find(task.id).attempts
    @handler.send(:cache_suno_delivery_receipt, BackgroundTask.find(task.id), [{ 'message_id' => 81 }])
    cached = BackgroundTask.find(task.id).params_hash['delivery_result'].first
    refute cached.key?('audio_url')
    assert_equal lyrics, cached['lyrics']
    assert_equal 'source <url-redacted> remains private', cached['note']
  end

  # --- resolve_delivery_lyrics: lyrics fallback for add_vocals/cover_audio ---

  # compose_song path: `params['lyrics']` is set locally at submit time and
  # wins over whatever Suno echoes back in the clip.
  def test_resolve_delivery_lyrics_prefers_params_when_present
    clips = [{ lyrics: 'suno-echoed' }]
    result = @handler.send(:resolve_delivery_lyrics, { 'lyrics' => 'composed locally' }, clips)
    assert_equal 'composed locally', result
  end

  # cover_audio / add_vocals path: no local lyrics → fall through to the
  # clip's `:lyrics` (mapped from Suno's response.sunoData[].prompt).
  def test_resolve_delivery_lyrics_falls_back_to_clip_when_params_empty
    clips = [{ lyrics: "[Verse] cover lyrics from suno" }]
    result = @handler.send(:resolve_delivery_lyrics, {}, clips)
    assert_equal "[Verse] cover lyrics from suno", result
  end

  # `params['lyrics']` of whitespace-only is treated as empty and falls
  # through — guards against an old retry path stashing a blank string.
  def test_resolve_delivery_lyrics_treats_whitespace_params_as_empty
    clips = [{ lyrics: 'real lyrics' }]
    result = @handler.send(:resolve_delivery_lyrics, { 'lyrics' => "   \n  " }, clips)
    assert_equal 'real lyrics', result
  end

  # If neither source has anything, return empty so the caller skips the
  # sendMessage call entirely (the lone caller has `return if lyrics.empty?`).
  def test_resolve_delivery_lyrics_returns_empty_when_neither_present
    assert_equal '', @handler.send(:resolve_delivery_lyrics, {}, [{ lyrics: nil }])
    assert_equal '', @handler.send(:resolve_delivery_lyrics, {}, [])
    assert_equal '', @handler.send(:resolve_delivery_lyrics, { 'lyrics' => '' }, nil)
  end

  def test_resolve_delivery_lyrics_skips_an_echoed_prompt
    params = { 'theme' => "Sing about the sea  in German." }
    echo = { 'lyrics' => "  Sing about the sea\nin German." }
    assert_equal '', @handler.send(:resolve_delivery_lyrics, params, [echo])
    real = { lyrics: "[Verse]\nDas Meer ist weit." }
    assert_equal real[:lyrics], @handler.send(:resolve_delivery_lyrics, params, [echo, real])
  end

  def test_style_preserves_meter_and_exact_requirements_without_duplicate_tags
    brief = { 'music_requirements' => 'D Dorian (D, E, F, G, A, B, C), shifting meter 5/4, 7/8, Rhodes electric piano' }
    style = @handler.send(:constrain_style, 'instrumental, rhodes electric piano, Jazz fusion, jazz fusion',
                          brief, instrumental: true)
    assert_equal "instrumental, #{brief['music_requirements']}, Jazz fusion", style
  end

  # --- resolve_cover_prompt: lyrics-vs-topic → customMode mapping ---
  #
  # Bug context: pre-split, the cover_audio tool had one `prompt` field that
  # the agent was filling with style descriptions ("Hungarian prog-rock 80s"),
  # which Suno literally sang as lyrics under hardcoded customMode=true.
  # The split forces the agent to pick a lane: literal lyrics → custom; topic
  # for auto-gen → non-custom.

  def test_resolve_cover_prompt_uses_lyrics_in_custom_mode
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => "[Verse 1]\nNeon nights\nFading lights",
        'topic'  => 'про ночь' }) # both set — lyrics wins
    assert_equal true, custom
    assert_match(/\[Verse 1\]/, prompt)
  end

  def test_resolve_cover_prompt_uses_topic_in_auto_mode_when_no_lyrics
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => '', 'topic' => 'про усталого программиста', 'title' => 'X' })
    assert_equal false, custom
    assert_equal 'про усталого программиста', prompt
  end

  def test_resolve_cover_prompt_truncates_topic_to_500_chars
    long = 'а' * 800
    _, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => '', 'topic' => long })
    assert_equal 500, prompt.length
  end

  def test_resolve_cover_prompt_falls_back_to_title_when_both_empty
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => '', 'topic' => '', 'title' => 'Кавер от 42FM' })
    assert_equal false, custom
    assert_equal 'Кавер от 42FM', prompt
  end

  def test_resolve_cover_prompt_treats_whitespace_lyrics_as_empty
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => "   \n  ", 'topic' => 'тема' })
    assert_equal false, custom
    assert_equal 'тема', prompt
  end

  # Back-compat: legacy in-flight tasks created before the split have only
  # `prompt` (no lyrics/topic keys). Treat as topic — we no longer trust the
  # agent to put real lyrics there, and topic is the safer interpretation.
  def test_resolve_cover_prompt_legacy_prompt_treated_as_topic
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'prompt' => 'про закат', 'title' => 'Sunset' })
    assert_equal false, custom
    assert_equal 'про закат', prompt
  end

  # When lyrics/topic keys exist (post-split task) but are both empty, do NOT
  # fall back to a stray legacy `prompt` — the new schema is authoritative.
  # Otherwise an agent-driven empty would silently pick up an old field.
  def test_resolve_cover_prompt_ignores_legacy_prompt_when_split_keys_present
    _, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => '', 'topic' => '', 'prompt' => 'old style desc',
        'title' => 'New Title' })
    assert_equal 'New Title', prompt
  end

  # Suno (V5_5/V6) caps custom-mode prompt at ≤5000 chars. Long lyrics from a
  # paste-heavy agent (e.g. concatenated multi-song lyrics) must be
  # truncated rather than being rejected by Suno + burning retries.
  def test_resolve_cover_prompt_truncates_lyrics_to_5000_chars
    long_lyrics = '[Verse 1]' + 'а' * 10_000
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => long_lyrics, 'topic' => '' })
    assert_equal true, custom
    assert_equal 5000, prompt.length
  end

  # Tool description claims `lyrics`/`topic` are ignored when
  # `instrumental=true`. Handler must honor that contract: force
  # auto-mode + a sensible non-empty prompt (Suno still requires `prompt`
  # to exist; it just won't sing it under instrumental).
  def test_resolve_cover_prompt_instrumental_forces_auto_mode_and_uses_title
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'instrumental' => true,
        'lyrics' => "[Verse 1]\nshould be ignored",
        'topic'  => 'should also be ignored',
        'title'  => 'Minus Track' })
    assert_equal false, custom
    assert_equal 'Minus Track', prompt
  end

  def test_resolve_cover_prompt_instrumental_falls_back_when_title_empty
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'instrumental' => true, 'lyrics' => '', 'topic' => '', 'title' => '' })
    assert_equal false, custom
    assert_equal 'Кавер', prompt
  end

  # JSON-null pinning: an agent that emits {"lyrics": null, "topic": null}
  # parses to {'lyrics' => nil, 'topic' => nil}. `nil.to_s.strip == ""` so
  # both branches fall through to the title fallback (NOT to legacy prompt
  # — the gate `!key?('lyrics')` returns false because the key IS present
  # with value nil). This pins the desired behaviour.
  def test_resolve_cover_prompt_handles_json_null_lyrics_and_topic
    custom, prompt = @handler.send(:resolve_cover_prompt,
      { 'lyrics' => nil, 'topic' => nil, 'prompt' => 'legacy field',
        'title' => 'Fresh Title' })
    assert_equal false, custom
    assert_equal 'Fresh Title', prompt,
                 'must not silently fall back to legacy prompt when split keys are present-but-nil'
  end

  # End-to-end submit_cover_audio test: instrumental=true + lyrics='X' →
  # SunoClient receives custom_mode=false + prompt=title (NOT prompt=lyrics).
  # Pins the description-vs-handler contract from finding #2 of the post-hoc
  # code review of the lyrics/topic split.
  def test_cover_revision_ambiguous_submission_is_not_replayed
    task = BackgroundTask.create!(task_type: 'suno_cover_audio', chat_id: CHAT, max_attempts: 60,
      params: { upload_url: 'https://example.com/in.mp3', revision_of_task_id: 3, user_uid: 1 }.to_json)
    client = Object.new
    attempts = 0
    client.define_singleton_method(:cover_audio) do |**|
      attempts += 1
      raise Net::ReadTimeout
    end
    runner = TaskRunner.new(DeliveryApi.new)
    SunoClient.stub(:new, client) { 2.times { runner.process_one(task.id) } }
    assert_equal 1, attempts
    assert_equal 'submit_outcome_unknown', task.reload.result_hash.fetch('error')
  end

  def test_submit_cover_audio_instrumental_overrides_lyrics_in_suno_payload
    captured = []
    suno_stub = Object.new
    suno_stub.define_singleton_method(:cover_audio) do |**kw|
      captured << kw
      'fake-suno-task-id'
    end
    SunoClient.singleton_class.send(:alias_method, :__new, :new)
    SunoClient.singleton_class.send(:define_method, :new) { suno_stub }

    task = BackgroundTask.create!(
      task_type: 'suno_cover_audio', chat_id: CHAT, max_attempts: 60,
      params: { upload_url: 'https://example.com/in.mp3',
                style: 'jazz', title: 'Minus Track',
                lyrics: "[Verse 1]\nshould not be sung",
                topic: '', instrumental: true, model: 'V6', max_mode: true,
                user_uid: 1 }.to_json
    )
    api = OpenStruct.new
    @handler.send(:submit_cover_audio, task, api)

    kw = captured.last
    assert_equal false,         kw[:custom_mode], 'instrumental must force auto-mode'
    assert_equal 'Minus Track', kw[:prompt],     'instrumental must replace lyrics with title'
    assert_equal true,          kw[:instrumental]
    assert_equal 'jazz',        kw[:style]
    assert_equal true,          kw[:max_mode]
    assert_equal 'V6',          kw[:model], 'the task\'s model reaches SunoClient'
  ensure
    SunoClient.singleton_class.send(:alias_method, :new, :__new) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new)      rescue nil
  end

  # Pins the regression that motivated the compose_song theme/lyrics split:
  # when params['lyrics'] is nil, compose_and_submit_generate must call
  # GptMaster.new(setting: 'lyrics') (the dedicated Sonnet composer). Pre-
  # split, the agent always inline-composed via the `agent` setting
  # (DeepSeek), bypassing the Sonnet upgrade entirely. We assert the
  # `setting:` kwarg by stubbing GptMaster.new and capturing it.
  # --- Error-detail propagation: Suno errorCode/errorMessage → agent ---
  #
  # Pre-fix, mark_failed_and_notify built the agent_event summary from
  # generic categorical reason ('suno_failed', 'wav_failed', ...) only —
  # the actual Suno error (e.g. "[413] Uploaded audio matches existing
  # work of art") was logged with WARN and discarded. The agent had to
  # guess copyright reject vs content flag vs worker hiccup. Now poll_*
  # methods return { failed: true, error: '<detail>' } and handlers thread
  # error_detail through to the summary.
  #
  # These tests pin the contract from the Suno API response down to the
  # agent_event params['summary'] string.

  # Stub api.sendMessage — mark_failed_and_notify sends a user-facing chat
  # message via api.sendMessage; tests don't need a real bot, just a
  # responder. Returns a minimal Response-shaped object so
  # Message.persist_bot_reply doesn't crash.
  def silent_api
    Class.new {
      def sendMessage(**); OpenStruct.new(result: OpenStruct.new(message_id: 999)); end
    }.new
  end

  def test_mark_failed_and_notify_appends_error_detail_to_agent_event_summary
    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      external_id: 'sun-task-failed',
      params: { topic: 'про любовь', genre: 'рок', artist: '', user_uid: 1 }.to_json
    )
    @handler.send(:mark_failed_and_notify, task, silent_api,
                  'suno_failed',
                  error_detail: 'Suno [413]: Uploaded audio matches existing work of art')

    event = BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event').last
    refute_nil event, 'mark_failed_and_notify must emit agent_event'
    summary = event.params_hash['summary']
    assert_match(/Тема: про любовь/,                            summary)
    assert_match(/Причина: suno_failed/,                         summary)
    assert_match(/413/,                                          summary)
    assert_match(/Uploaded audio matches existing work of art/,  summary)
  end

  def test_mark_failed_and_notify_summary_omits_detail_block_when_nil
    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      external_id: 'sun-task-bare', params: { topic: 'X', genre: 'pop' }.to_json
    )
    @handler.send(:mark_failed_and_notify, task, silent_api, 'suno_failed')
    event = BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event').last
    summary = event.params_hash['summary']
    refute_match(/\| Suno/, summary, 'must not append empty detail block when error_detail is nil')
  end

  # End-to-end through poll_and_deliver: feed a stubbed poll_once that
  # returns { failed: true, error: '...' } and assert the same detail
  # reaches the agent_event summary.
  def test_poll_and_deliver_propagates_failure_hash_detail_to_agent_event
    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      external_id: 'sun-task-e2e',
      params: { topic: 'про шефа', genre: 'pop', artist: '', user_uid: 1 }.to_json
    )

    suno_stub = Object.new
    suno_stub.define_singleton_method(:poll_once) { |_id|
      { failed: true, error: 'Suno [413]: Copyright reject' }
    }
    SunoClient.singleton_class.send(:alias_method, :__new, :new)
    SunoClient.singleton_class.send(:define_method, :new) { suno_stub }

    @handler.send(:poll_and_deliver, task, silent_api)

    event = BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event').last
    refute_nil event
    assert_match(/Copyright reject/, event.params_hash['summary'])
  ensure
    SunoClient.singleton_class.send(:alias_method, :new, :__new) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new)      rescue nil
  end

  def test_explicit_style_survives_title_and_lyric_composition_and_submit_retry
    style = 'defiant and confrontational tone with hidden affection, 130 bpm'
    [:verbatim, :instrumental, :write].each do |mode|
      task = make_song_task(with_cover_art: false, external_id: nil, title: nil, forum_thread_id: 7)
      words = mode == :verbatim ? "[Verse]\nЯ рядом" : nil
      task.update!(params: task.params_hash.merge(
        'music_requirements' => style, 'explicit_style' => true, 'instrumental' => mode == :instrumental,
        'lyrics' => words, 'prompt_context' => '[]', 'genre' => 'рок', 'model' => 'V6_1').to_json)
      calls = []
      composer = lambda do |prompt, purpose:, **|
        calls << purpose
        assert_includes prompt, style
        { title: 'На связи', tags: 'buried tenderness, techno, 90 BPM',
          lyrics: mode == :write ? FULL_SONG : nil }.compact.to_json
      end
      payloads = []
      client = Object.new
      client.define_singleton_method(:submit) do |**payload|
        payloads << payload
        raise SunoClient::SubmitError.new(430, 'Suno /api/v1/generate failed: code=430 call frequency too high') if payloads.one?
        'accepted'
      end
      @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
        @handler.stub(:song_composer_response, composer) do
          SunoClient.stub(:new, client) do
            assert_equal :pending, @handler.call(BackgroundTask.find(task.id), silent_api)
            assert_equal :pending, @handler.call(BackgroundTask.find(task.id), silent_api)
          end
        end
      end
      assert_equal [mode == :write ? 'suno_compose' : 'suno_tags'], calls
      assert_equal [style, style], payloads.map { |body| body[:tags] }
      assert_equal [mode == :write ? FULL_SONG : words], payloads.map { |body| body[:lyrics] }.uniq
      assert_equal ['На связи'], payloads.map { |body| body[:title] }.uniq
    end
  end

  def test_untitled_tracks_are_named_in_the_existing_composer_call_and_reuse_the_name
    [[:instrumental, 'Соль в кармане'], [:vocal, 'Turn Up the Sound'], [:verbatim, 'Свет в окне']].each do |mode, name|
      task = make_song_task(with_cover_art: false, external_id: nil, title: nil, forum_thread_id: 7)
      verbatim = "[Verse]\nМой свет в окне" if mode == :verbatim
      task.update!(params: task.params_hash.merge(
        'request' => 'Сочини трек', 'prompt_context' => '[]', 'instrumental' => mode == :instrumental,
        'lyrics' => verbatim, 'genre' => 'рок', 'model' => 'V6_1').to_json)
      calls = []
      composer = lambda do |prompt, purpose:, json_schema:, **|
        calls << purpose
        expected = mode == :vocal ? %w[lyrics tags title] : %w[tags title]
        assert_equal true, json_schema[:strict]
        assert_equal false, json_schema.dig(:schema, :additionalProperties)
        assert_equal expected, json_schema.dig(:schema, :required)
        assert_equal expected, json_schema.dig(:schema, :properties).keys
        refute_includes prompt, '<title>'
        refute_includes prompt, '[Chorus: female mezzo-soprano' unless mode == :vocal
        assert_includes prompt, verbatim.to_json if verbatim
        { lyrics: mode == :vocal ? FULL_SONG : nil, tags: 'rock, reverb', title: name }.compact.to_json
      end
      submits = []
      client = Object.new
      client.define_singleton_method(:submit) do |**payload|
        submits << payload
        raise SunoClient::SubmitError.new(430, 'Suno /api/v1/generate failed: code=430 call frequency too high') if submits.one?
        "accepted-#{mode}"
      end
      @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
        @handler.stub(:song_composer_response, composer) do
          SunoClient.stub(:new, client) do
            assert_equal :pending, @handler.call(BackgroundTask.find(task.id), silent_api)
            assert_equal name, BackgroundTask.find(task.id).params_hash['title']
            assert_equal :pending, @handler.call(BackgroundTask.find(task.id), silent_api)
          end
        end
      end
      assert_equal [mode == :vocal ? 'suno_compose' : 'suno_tags'], calls
      assert_equal [name, name], submits.map { |s| s[:title] }
      assert_equal [mode == :vocal ? FULL_SONG : verbatim], submits.map { |s| s[:lyrics] }.uniq
      refute_includes submits.first[:tags], '<title>'
    end
  end

  def test_untitled_instrumental_never_submits_a_missing_or_malformed_name
    invalid = [
      '', '<tags>rock</tags><title>Old format</title>', '{"tags":"rock","title":"A","title":"B"}',
      { tags: 'rock' }, { tags: 'rock', title: 'A', lyrics: 'unexpected verse' },
      { tags: 'rock', title: 42 }, { tags: 'rock', title: ' ' }, { tags: 'rock', title: 'x' * 81 },
      { tags: 'rock', title: '<title>A</title>' }, { tags: 'rock', title: "A\nB" },
      { tags: "rock\n[Verse]", title: 'Real Name' }
    ]
    invalid.each do |bad|
      task = make_song_task(with_cover_art: false, external_id: nil, title: nil)
      task.update!(params: task.params_hash.merge('instrumental' => true).to_json)
      @handler.stub(:song_composer_response, bad.is_a?(Hash) ? bad.to_json : bad) do
        SunoClient.stub(:new, -> { flunk 'Suno should not be called' }) do
          error = assert_raises(RuntimeError) { @handler.call(BackgroundTask.find(task.id), silent_api) }
          assert_match(/title/, error.message)
        end
      end
      assert_equal 1, BackgroundTask.find(task.id).params_hash['prompt_failures']
    end
  end

  def test_nested_title_cannot_leak_into_sung_lyrics
    task = make_song_task(with_cover_art: false, external_id: nil, title: nil, forum_thread_id: 7)
    task.update!(params: task.params_hash.merge('prompt_context' => '[]', 'genre' => 'рок').to_json)
    response = { lyrics: "#{FULL_SONG}\n<title>Do not sing</title>", tags: 'rock', title: 'Real Name' }.to_json
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
      @handler.stub(:song_composer_response, response) do
        SunoClient.stub(:new, -> { flunk 'Suno should not be called' }) do
          error = assert_raises(RuntimeError) { @handler.call(BackgroundTask.find(task.id), silent_api) }
          assert_match(/title/, error.message)
        end
      end
    end
    params = BackgroundTask.find(task.id).params_hash
    assert_equal 1, params['prompt_failures']
    refute params['song_prepared']
  end

  def test_one_verse_punk_draft_retries_before_any_suno_request
    task = make_song_task(with_cover_art: false, external_id: nil, forum_thread_id: 7)
    task.update!(params: task.params_hash.merge(
      'request' => 'Спой песню колхозный панк на 6.1 в Max Mode', 'genre' => 'панк',
      'topic' => 'Уборка урожая', 'model' => 'V6_1', 'max_mode' => true, 'prompt_context' => '[]'
    ).to_json)
    task = BackgroundTask.find(task.id)
    fragment = "[Intro]\n(accordion pickup)\nПоехали!\n[Verse]\nРаз\nДва\nТри\nЧетыре\n" +
               ("[Solo]\n(guitar)\n...\n" * 4)
    drafts = [fragment, FULL_SONG]
    compose = ->(prompt, **) {
      assert_includes prompt, 'Минимум 12 вокальных строк'
      "<lyrics>#{drafts.shift}</lyrics><tags>punk, accordion</tags>"
    }
    submissions = []
    client = Object.new
    client.define_singleton_method(:submit) { |**payload| submissions << payload; 'accepted' }
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
      @handler.stub(:song_composer_response, compose) do
        SunoClient.stub(:new, client) do
          error = assert_raises(RuntimeError) { @handler.call(task, silent_api) }
          assert_includes error.message, 'only 5 vocal lines'
          assert_empty submissions
          task = BackgroundTask.find(task.id)
          params = task.params_hash
          assert_equal 1, params['prompt_failures']
          refute params['song_prepared']
          refute params['lyrics']
          assert_nil task.external_id
          assert_equal :pending, @handler.call(task, silent_api)
        end
      end
    end
    assert_empty drafts
    assert_equal 1, submissions.size
    assert_equal [FULL_SONG, 'V6_1', true], submissions.first.values_at(:lyrics, :model, :max_mode)
  end

  def test_accented_revision_preserves_exact_chorus_and_local_performance_cues
    chorus = "Ма́лая окта́ва\nКа́талог"
    original = "[Verse]\nБасовый ключ\n[Chorus]\n#{chorus}"
    task = make_song_task(with_cover_art: false, external_id: nil, title: nil, forum_thread_id: 7)
    task.update!(params: task.params_hash.merge(
      'request' => 'Расставь ударения. Примени все приёмы.', 'prior_lyrics' => original,
      'revision_feedback' => 'Фермата и ритенуто', 'chorus' => chorus, 'model' => 'V6_1', 'prompt_context' => '[]',
      'music_requirements' => 'fermata, ritenuto'
    ).to_json)
    expected = original.sub('Басовый', 'Басо́вый').sub('[Chorus]', "[Chorus]\n[Hold final vowel]")
    composer = lambda do |prompt, **|
      assert_includes prompt, 'U+0301'
      assert_includes prompt, 'в исходном порядке'
      assert_includes prompt, 'одним слышимым действием'
      assert_includes prompt, 'fermata, ritenuto'
      { lyrics: expected.sub('Басо́вый', 'Ба́совый'), tags: 'folk', title: 'На струне' }.to_json
    end
    payloads = []
    client = Object.new
    client.define_singleton_method(:submit) { |**args| payloads << args; 'accepted' }
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
      @handler.stub(:song_composer_response, composer) do
        SunoClient.stub(:new, client) { assert_equal :pending, @handler.call(BackgroundTask.find(task.id), silent_api) }
      end
    end
    assert_equal expected, BackgroundTask.find(task.id).params_hash['lyrics']
    assert_equal [expected], payloads.map { |body| body[:lyrics] }
    assert_empty @handler.send(:choruses, "[Chorus]\n[Hold final vowel]\n[Verse]\n#{chorus}")
  end

  def test_dictionary_only_repairs_unambiguous_marked_words
    phrase = "[Зво́нит]\n(ба́совый) ЗВО́НИШЬ, за́мок, замо́к, узнаю́, го́лоса, трава, огонёк."
    assert_equal phrase.sub('ЗВО́НИШЬ', 'ЗВОНИ́ШЬ'), SunoStress.correct(phrase)
    assert_equal 'Место знако́мо', SunoStress.correct('Место знакомо́')
    assert_equal 'Его́ она́ пою́', SunoStress.correct('Е́го о́на по́ю')
  end

  def test_incomplete_revision_retries_from_original_before_suno
    task = make_song_task(with_cover_art: false, external_id: nil, title: nil, forum_thread_id: 7)
    original = ("[Verse]\n" + "Половинка с точкой\n" * 8 + "[Chorus]\n" + "Считаем доли\n" * 4) * 3
    task.update!(params: task.params_hash.merge(
      'prior_lyrics' => original, 'revision_feedback' => 'Расставь ударения', 'prompt_context' => '[]', 'model' => 'V6_1'
    ).to_json)
    corrected = original.strip.gsub('Половинка', 'Полови́нка').gsub('[Verse]', '[Verse: legato]')
    empty_chorus = corrected.sub("[Chorus]\n", '').sub('[Verse: legato]', "[Chorus]\n(softly)\n[Verse: legato]")
    drafts = [original.lines.first(8).join + 'Пол exercise', empty_chorus, corrected]
    compose = ->(prompt, **) {
      assert_includes prompt, '36 вокальных строк'
      { lyrics: drafts.shift, tags: 'acoustic pop', title: 'С листа' }.to_json
    }
    submissions = []
    client = Object.new
    client.define_singleton_method(:submit) { |**payload| submissions << payload; 'accepted' }
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
      @handler.stub(:song_composer_response, compose) do
        SunoClient.stub(:new, client) do
          ['only 8 vocal lines', 'chorus'].each_with_index do |message, i|
            error = assert_raises(RuntimeError) { @handler.call(BackgroundTask.find(task.id), silent_api) }
            assert_includes error.message, message
            params = BackgroundTask.find(task.id).params_hash
            assert_equal i + 1, params['prompt_failures']
            assert_equal original, params['prior_lyrics']
            refute params['song_prepared']
            refute params['lyrics']
            assert_empty submissions
          end
          assert_equal :pending, @handler.call(BackgroundTask.find(task.id), silent_api)
        end
      end
    end
    assert_equal [corrected], submissions.map { |payload| payload[:lyrics] }
  end

  def test_revision_language_guard_checks_sung_words_only
    task = BackgroundTask.new(chat_id: CHAT)
    brief = { 'prompt_context' => '[]', 'forum_thread_id' => 7, 'prior_lyrics' => "[Verse]\nНаше радио!" }
    compose = ->(lyrics, **options) {
      @handler.stub(:song_composer_response, "<lyrics>#{lyrics}</lyrics><tags>pop</tags>") do
        @handler.send(:compose_lyrics_and_tags, brief.merge(options), task, genre: 'поп', artist: '', title: 'Эфир').first
      end
    }
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
      assert_raises(RuntimeError) { compose.call("[Verse]\nПол exercise") }
      assert_raises(RuntimeError) { compose.call("[Verse]\n(softly)", 'short_form' => true) }
      assert_raises(RuntimeError) { compose.call("[Verse]\nРаз\nДва\n[Chorus]", 'prior_lyrics' => "[Verse]\nРаз два\n[Chorus]\nЭфир") }
      words = "[Verse: legato]\n(softly) На́ше ра́дио!"
      assert_equal words, compose.call(words)
      assert_equal 'Our radio!', compose.call('Our radio!', 'revision_language_change' => true)
      assert_equal 'Эфир', compose.call('Эфир', 'short_form' => true, 'prior_lyrics' => "Наше\nрадио")
    end
  end

  def test_short_requests_and_targeted_revisions_can_keep_a_few_lines
    task = BackgroundTask.new(chat_id: CHAT)
    brief = { 'prompt_context' => '[]', 'forum_thread_id' => 7 }
    lyrics = "[Hook]\nНаше радио!"
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}.') do
      @handler.stub(:song_composer_response, "<lyrics>#{lyrics}</lyrics><tags>punk</tags>") do
        [{ 'short_form' => true }, { 'prior_lyrics' => 'Радио!', 'revision_feedback' => 'Add one word' }].each do |fields|
          result = @handler.send(:compose_lyrics_and_tags, brief.merge(fields), task, genre: 'панк', artist: '', title: 'Эфир')
          assert_equal [lyrics, 'punk', 'Эфир'], result
        end
      end
    end
  end

  # Combined-call refactor: when params['lyrics'] is empty, the handler now
  # makes ONE Sonnet call (purpose: 'suno_compose') that returns both lyrics
  # and tags in <lyrics>...</lyrics><tags>...</tags> XML blocks. Setting is
  # still 'lyrics' (Anthropic Sonnet 4.6).
  def test_compose_and_submit_generate_uses_lyrics_setting_when_lyrics_empty
    Settings.singleton_class.send(:define_method, :suno) {
      { 'lyrics_prompt' => 'Compose: {REQUEST} | {GENRE} | {ARTIST} | {CONTEXT} | {KNOWLEDGE}' }
    } unless Settings.respond_to?(:suno)

    captured_settings = []
    fake_gpt = Object.new
    fake_gpt.define_singleton_method(:call_with_outcome) {
      GptMaster::CallOutcome.new(status: :ok, text: "<lyrics>\n#{FULL_SONG}\n</lyrics>\n\n<tags>\njazz, smooth, mellow, late night, lo-fi, brushed drums, upright bass, soft piano\n</tags>")
    }
    GptMaster.singleton_class.send(:alias_method, :__new, :new)
    GptMaster.singleton_class.send(:define_method, :new) do |_msgs, **opts|
      captured_settings << opts[:setting]
      fake_gpt
    end

    suno_stub = Object.new
    suno_stub.define_singleton_method(:submit) { |**_| 'fake-suno-id' }
    SunoClient.singleton_class.send(:alias_method, :__new, :new)
    SunoClient.singleton_class.send(:define_method, :new) { suno_stub }

    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'Test', lyrics: nil,
                topic: 'про шефа', genre: 'поп', user_uid: 1 }.to_json
    )
    api = OpenStruct.new
    @handler.send(:compose_and_submit_generate, task, api)

    assert_includes captured_settings, 'lyrics',
                    "expected GptMaster.new(setting: 'lyrics') for Sonnet composition; got #{captured_settings.inspect}"
  ensure
    GptMaster.singleton_class.send(:alias_method, :new, :__new)  rescue nil
    GptMaster.singleton_class.send(:remove_method, :__new)       rescue nil
    SunoClient.singleton_class.send(:alias_method, :new, :__new) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new)      rescue nil
  end

  # Regression for prod task 1360 (2026-05-18): agent submitted a Suno gen
  # with empty `artist` and 8 generic NDH tags. The old enrichment heuristic
  # only fired when artist was non-empty / tags were <=3 / tags matched
  # GENRES.values exactly — none of those applied, so enrichment was skipped
  # and the agent's generic tags went straight to Suno. New contract: handler
  # ALWAYS runs the dedicated LLM call. With the combined refactor, the
  # lyrics-empty path uses purpose:'suno_compose' (one call producing both
  # lyrics and tags). This test pins that — tags is NOT in params, artist is
  # empty, yet GptMaster.new(purpose: 'suno_compose') still gets called.
  def test_compose_and_submit_generate_always_runs_tag_enrichment
    Settings.singleton_class.send(:define_method, :suno) {
      { 'lyrics_prompt' => 'Compose: {REQUEST} | {GENRE} | {ARTIST} | {CONTEXT} | {KNOWLEDGE}' }
    } unless Settings.respond_to?(:suno)

    fake_gpt = Object.new
    fake_gpt.define_singleton_method(:call_with_outcome) {
      GptMaster::CallOutcome.new(status: :ok, text: "<lyrics>\n#{FULL_SONG}\n</lyrics>\n<tags>\nindustrial metal, theatrical, mid-tempo stomp, heavy riffs, German vocals, dark, powerful, glossy production\n</tags>")
    }
    captured_purposes = []
    GptMaster.singleton_class.send(:alias_method, :__new, :new)
    GptMaster.singleton_class.send(:define_method, :new) do |_msgs, **opts|
      captured_purposes << opts[:purpose]
      fake_gpt
    end

    suno_stub = Object.new
    suno_stub.define_singleton_method(:submit) { |**_| 'fake-suno-id' }
    SunoClient.singleton_class.send(:alias_method, :__new, :new)
    SunoClient.singleton_class.send(:define_method, :new) { suno_stub }

    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'Weiße Birke', lyrics: nil, topic: 'про березу',
                genre: 'industrial metal', artist: '', user_uid: 1 }.to_json
    )
    api = OpenStruct.new
    @handler.send(:compose_and_submit_generate, task, api)

    assert_includes captured_purposes, 'suno_compose',
                    'combined-call composition must always run regardless of artist/tags state'
  ensure
    GptMaster.singleton_class.send(:alias_method, :new, :__new)  rescue nil
    GptMaster.singleton_class.send(:remove_method, :__new)       rescue nil
    SunoClient.singleton_class.send(:alias_method, :new, :__new) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new)      rescue nil
  end

  # User-supplied lyrics path: when params['lyrics'] is non-empty (verbatim
  # text from the user), the handler SKIPS the combined call and falls back
  # to the tags-only LLM call (purpose: 'suno_tags'). Pins that branch.
  def test_compose_and_submit_generate_uses_tags_only_when_lyrics_provided
    Settings.singleton_class.send(:define_method, :suno) {
      { 'lyrics_prompt' => 'should-not-be-used' }
    } unless Settings.respond_to?(:suno)

    captured_purposes = []
    fake_gpt = Object.new
    fake_gpt.define_singleton_method(:call_with_outcome) { GptMaster::CallOutcome.new(status: :ok, text: 'jazz, smooth, brushed drums') }
    GptMaster.singleton_class.send(:alias_method, :__new, :new)
    GptMaster.singleton_class.send(:define_method, :new) do |_msgs, **opts|
      captured_purposes << opts[:purpose]
      fake_gpt
    end

    suno_stub = Object.new
    suno_stub.define_singleton_method(:submit) { |**_| 'fake-suno-id' }
    SunoClient.singleton_class.send(:alias_method, :__new, :new)
    SunoClient.singleton_class.send(:define_method, :new) { suno_stub }

    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'Verbatim', lyrics: "[Verse]\nUser-supplied lyrics here\n[Outro]\nThe end",
                topic: '', genre: 'джаз', artist: '', user_uid: 1 }.to_json
    )
    api = OpenStruct.new
    @handler.send(:compose_and_submit_generate, task, api)

    assert_includes    captured_purposes, 'suno_tags',
                       'verbatim-lyrics path must fall back to tags-only LLM call'
    refute_includes captured_purposes, 'suno_compose',
                       'verbatim-lyrics path must NOT invoke the combined call'
  ensure
    GptMaster.singleton_class.send(:alias_method, :new, :__new)  rescue nil
    GptMaster.singleton_class.send(:remove_method, :__new)       rescue nil
    SunoClient.singleton_class.send(:alias_method, :new, :__new) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new)      rescue nil
  end

  # Malformed combined response (missing <lyrics> or <tags> block) must
  # raise, so compose_and_submit_generate's bail_or_retry kicks in via the
  # prompt_failures counter — same retry path the lyrics-only call had.
  def test_song_composition_respects_agent_decision_to_skip_native_facts
    task = BackgroundTask.new(chat_id: CHAT)
    HindsightMemory.stub(:fact_search?, true) do
      @handler.stub(:get_relevant_knowledge, ->(*) { flunk 'unrequested song memory lookup' }) do
        @handler.stub(:lyrics_prompt, -> { throw :prompt_ready, true }) do
          assert catch(:prompt_ready) {
            @handler.send(:compose_lyrics_and_tags, { 'topic' => 'осень', 'prompt_context' => '[]' },
                          task, genre: 'рок', artist: '', title: 'Осень')
          }
        end
      end
    end
  end

  def test_compose_lyrics_and_tags_raises_on_missing_xml_blocks
    Settings.singleton_class.send(:define_method, :suno) {
      { 'lyrics_prompt' => 'Compose: {REQUEST} | {GENRE} | {ARTIST} | {CONTEXT} | {KNOWLEDGE}' }
    } unless Settings.respond_to?(:suno)

    fake_gpt = Object.new
    fake_gpt.define_singleton_method(:call_with_outcome) { GptMaster::CallOutcome.new(status: :ok, text: '<lyrics>only lyrics, no tags block</lyrics>') }
    GptMaster.singleton_class.send(:alias_method, :__new, :new)
    GptMaster.singleton_class.send(:define_method, :new) { |_msgs, **_| fake_gpt }

    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'Test', lyrics: nil, topic: 'про осень',
                genre: 'рок', artist: '', user_uid: 1 }.to_json
    )

    err = assert_raises(RuntimeError) do
      @handler.send(:compose_lyrics_and_tags, task.params_hash, task,
                    genre: 'рок', artist: '', title: 'Test')
    end
    assert_match(/missing <tags> block/, err.message)
  ensure
    GptMaster.singleton_class.send(:alias_method, :new, :__new) rescue nil
    GptMaster.singleton_class.send(:remove_method, :__new)      rescue nil
  end

  # Pins the end-to-end thread of `negative_tags` from BackgroundTask.params
  # (written by compose_song agent tool) → SunoClient#submit kwarg → Suno's
  # `negativeTags` POST field. Regression guard for the post-review fix that
  # moved negatives out of TAGS_PROMPT's inline ladder into a structured
  # channel.
  def test_compose_and_submit_generate_threads_negative_tags_to_suno_submit
    Settings.singleton_class.send(:define_method, :suno) {
      { 'lyrics_prompt' => 'Compose: {REQUEST} | {GENRE} | {ARTIST} | {CONTEXT} | {KNOWLEDGE}' }
    } unless Settings.respond_to?(:suno)

    fake_gpt = Object.new
    fake_gpt.define_singleton_method(:call_with_outcome) {
      GptMaster::CallOutcome.new(status: :ok, text: "<lyrics>\n#{FULL_SONG}\n</lyrics>\n<tags>\nrock, anthemic, mid-tempo, distorted guitars, male vocals, dark, powerful, glossy\n</tags>")
    }
    GptMaster.singleton_class.send(:alias_method, :__new, :new)
    GptMaster.singleton_class.send(:define_method, :new) { |_msgs, **_opts| fake_gpt }

    captured = []
    suno_stub = Object.new
    suno_stub.define_singleton_method(:submit) { |**kw| captured << kw; 'fake-suno-id' }
    SunoClient.singleton_class.send(:alias_method, :__new, :new)
    SunoClient.singleton_class.send(:define_method, :new) { suno_stub }

    task = BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      # `tags` deliberately omitted from params — the agent's compose_song
      # tool no longer supplies it; handler regenerates via the combined call.
      # The fake_gpt stub above returns XML-shaped output so the parser is happy.
      params: { negative_tags: 'female vocals, slow tempo',
                title: 'Test', lyrics: nil, topic: 'про шефа',
                genre: 'рок', user_uid: 1 }.to_json
    )
    api = OpenStruct.new
    @handler.send(:compose_and_submit_generate, task, api)

    assert_equal 'female vocals, slow tempo', captured.last[:negative_tags],
                 'compose_and_submit_generate must thread params.negative_tags into SunoClient#submit'
  ensure
    GptMaster.singleton_class.send(:alias_method, :new, :__new)  rescue nil
    GptMaster.singleton_class.send(:remove_method, :__new)       rescue nil
    SunoClient.singleton_class.send(:alias_method, :new, :__new) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new)      rescue nil
  end

  def test_locked_chorus_and_music_requirements_survive_submit_retry_and_repoll
    Settings.singleton_class.send(:define_method, :suno) { { 'model' => 'V6_WILD' } } unless Settings.respond_to?(:suno)
    chorus = 'Beware! The Dorian day is coming!'
    requirement = 'D Dorian; melody and harmony: D E F G A B C'
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'Dorian', genre: 'metal', topic: 'A celebration',
                chorus: chorus, music_requirements: requirement, request: 'Write in D Dorian',
                prompt_context: '[{"msg":"Same topic"}]' }.to_json)
    lyrics = FULL_SONG.sub('Turn up the sound', chorus)
    prompts = []
    composer = ->(messages, **opts) do
      prompts << [messages.first[:content], opts[:purpose]]
      Object.new.tap do |stub|
        stub.define_singleton_method(:call_with_outcome) do
          GptMaster::CallOutcome.new(status: :ok, text: "<lyrics>#{lyrics}</lyrics><tags>metal, cello</tags>")
        end
      end
    end
    submits = []
    client = Object.new
    client.define_singleton_method(:submit) do |**kwargs|
      submits << kwargs
      raise SunoClient::SubmitError.new(430, 'Suno /api/v1/generate failed: code=430 call frequency too high') if submits.length == 1
      "suno-submission-#{submits.length}"
    end
    client.define_singleton_method(:poll_once) { |_| :retry }
    @handler.stub(:lyrics_prompt, 'Write {REQUEST}; context: {CONTEXT}') do
      GptMaster.stub(:new, composer) do
        SunoClient.stub(:new, client) do
          assert_equal :pending, @handler.call(task, silent_api)
          assert_equal :pending, @handler.call(task.reload, silent_api)
          assert_equal :pending, @handler.call(task.reload, silent_api)
          assert_equal :pending, @handler.call(task.reload, silent_api)
        end
      end
    end
    assert_equal ['suno_compose'], prompts.map(&:last)
    assert_includes prompts.first.first, chorus
    assert_includes prompts.first.first, requirement
    assert_includes prompts.first.first, 'Same topic'
    assert_equal 2, submits.length
    assert_equal 1, submits.uniq.length
    assert_equal lyrics, submits.first[:lyrics]
    assert_includes submits.first[:tags], requirement
  end

  def test_instrumental_uses_style_only_and_ignores_provider_lyrics_at_delivery
    Settings.singleton_class.send(:define_method, :suno) { { 'model' => 'V6_WILD' } } unless Settings.respond_to?(:suno)
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'Dorian', genre: 'jazz', instrumental: true, lyrics: 'stale',
                music_requirements: 'D Dorian only', request: 'Instrumental in D Dorian' }.to_json)
    captured = {}
    composer = ->(messages, **opts) do
      captured[:prompt] = messages.first[:content]
      captured[:purpose] = opts[:purpose]
      Object.new.tap do |stub|
        stub.define_singleton_method(:call_with_outcome) { GptMaster::CallOutcome.new(status: :ok, text: 'жпт не жпт') }
      end
    end
    client = Object.new
    client.define_singleton_method(:submit) do |**kwargs|
      captured[:submission] = kwargs
      'suno-instrumental'
    end
    GptMaster.stub(:new, composer) do
      SunoClient.stub(:new, client) { assert_equal :pending, @handler.call(task, silent_api) }
    end
    assert_equal 'suno_tags', captured[:purpose]
    assert_includes captured[:prompt], 'D Dorian only'
    assert_equal true, captured[:submission][:instrumental]
    assert_nil captured[:submission][:lyrics]
    assert_includes captured[:submission][:tags], 'D Dorian only'
    refute_includes captured[:submission][:tags], 'жпт не жпт'
    assert_equal '', @handler.send(:resolve_delivery_lyrics, task.reload.params_hash, [{ 'lyrics' => 'Provider placeholder' }])
  end

  def test_explicit_composer_refusal_ends_with_one_notice_and_no_agent_event
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      params: { title: 'Song', genre: 'rock', instrumental: true, forum_thread_id: 73 }.to_json)
    composer = Object.new
    composer.define_singleton_method(:call_with_outcome) { GptMaster::CallOutcome.new(status: :refused) }
    notices = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**kwargs|
      notices << kwargs
      { 'result' => { 'message_id' => 123 } }
    end
    GptMaster.stub(:new, composer) do
      SunoClient.stub(:new, -> { flunk 'refused request must not be submitted' }) do
        TaskRunner.new(api).process_one(task)
      end
    end
    assert_equal 'failed', task.reload.status
    assert_equal 'composer_refused', task.result_hash['error']
    assert_equal [{ chat_id: CHAT, text: 'Модель отклонила запрос на песню.', message_thread_id: 73 }], notices
    assert_empty BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event')
  end

  def test_long_lyrics_are_one_document_with_the_original_text
    task = make_song_task(with_cover_art: false)
    text = "Рифма\n" * 700
    document = nil
    api = Object.new
    api.define_singleton_method(:sendMessage) { |**_| raise 'lyrics exceed text limit' }
    api.define_singleton_method(:sendDocument) do |**kwargs|
      document = kwargs
      document[:content] = kwargs[:document].read
      { 'result' => { 'message_id' => 123 } }
    end
    @handler.send(:send_song_lyrics, task, api, { 'forum_thread_id' => 17 }, 19, text)
    assert_equal 17, document[:message_thread_id]
    assert_equal 19, document[:reply_to_message_id]
    assert_equal text, document[:content].force_encoding('UTF-8')
  end
  # --- Permanent submit rejections (SunoClient#submit_error renders 400/401/
  # 404/413/429 bare) must fail in the handler with an agent_event — NOT be
  # re-raised into TaskRunner, whose permanent regex would post a raw
  # "Ошибка: …" and skip the agent_event (prod add-vocals 1044/1246/3789).

  def with_raising_client(method, message)
    stub = Object.new
    stub.define_singleton_method(method) { |**_| raise message }
    SunoClient.singleton_class.send(:alias_method, :__new_perm, :new)
    SunoClient.singleton_class.send(:define_method, :new) { stub }
    yield
  ensure
    SunoClient.singleton_class.send(:alias_method, :new, :__new_perm) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new_perm) rescue nil
  end

  def make_add_vocals_task
    BackgroundTask.create!(task_type: 'suno_add_vocals', chat_id: CHAT, max_attempts: 60,
                           params: { upload_url: 'https://example.com/in.mp3', theme: 'про море',
                                     lyrics: "[Verse]\nВолна идёт.", title: 'Море', style: 'soul', user_uid: 1 }.to_json)
  end

  def test_vocal_brief_composes_german_lyrics_and_reuses_them_on_submit_retry
    task = BackgroundTask.create!(task_type: 'suno_add_vocals', chat_id: CHAT, max_attempts: 60,
      params: { upload_url: 'https://example.com/in.mp3', theme: 'The sea at night', lyrics: nil,
                language: 'German', request: 'Подпой на немецком', max_mode: true, title: 'Meer', style: 'soul' }.to_json)
    lyrics = "[Verse]\nDas Meer ist weit.\n[Chorus]\nWir fahren heim."
    prompts = []
    result = Object.new
    result.define_singleton_method(:call_with_outcome) do
      GptMaster::CallOutcome.new(status: :ok, text: "<lyrics>#{lyrics}</lyrics>")
    end
    composer = ->(messages, **_) { prompts << messages.first[:content]; result }
    submissions = []
    client = Object.new
    client.define_singleton_method(:add_vocals) do |**kwargs|
      submissions << kwargs
      raise SunoClient::SubmitError.new(430, 'call frequency too high') if submissions.one?

      'provider-id'
    end

    GptMaster.stub(:new, composer) do
      SunoClient.stub(:new, client) do
        assert_equal :pending, @handler.call(task, silent_api)
        assert_equal :pending, @handler.call(task.reload, silent_api)
      end
    end
    assert_equal 1, prompts.size
    assert_includes prompts.first, 'Подпой на немецком'
    assert_includes prompts.first, 'German'
    assert_equal 2, submissions.size
    assert_equal submissions.first, submissions.last
    assert_equal true, submissions.last[:max_mode]
    assert_equal lyrics, submissions.last[:lyrics]
    refute submissions.last.key?(:prompt)
    assert_equal lyrics, @handler.send(:resolve_delivery_lyrics, task.reload.params_hash, [])
  end

  def test_removed_max_mode_model_fails_before_post_without_retry_or_uncertain_billing
    Settings.singleton_class.send(:define_method, :suno) { {} } unless Settings.respond_to?(:suno)
    params = { title: 'Sea', lyrics: 'Waves', tags: 'rock', style: 'rock', model: 'V6_1',
               max_mode: true, upload_url: 'https://example.com/song.mp3' }
    tasks = %w[suno_generate suno_cover_audio suno_add_vocals].map do |type|
      BackgroundTask.create!(task_type: type, chat_id: CHAT, max_attempts: 60, params: params.to_json)
    end
    Settings.stub(:suno, { 'model' => 'V5_5' }) do
      HTTParty.stub(:post, ->(*) { flunk 'Unsupported Max Mode must never reach Suno' }) do
        tasks.each do |task|
          assert_equal :failed, @handler.call(task, silent_api)
          persisted = BackgroundTask.find(task.id)
          assert_equal 'submit_rejected', persisted.result_hash['error']
          refute persisted.params_hash['submit_in_flight']
          assert_equal 0, persisted.retry_count
        end
      end
    end
  end

  def test_permanent_submit_rejection_fails_now_with_agent_event
    task = make_add_vocals_task
    msg = SunoClient::SubmitError.new(400, 'Suno /api/v1/generate/add-vocals failed: 400 No taskId in response: negativeTags is required')
    result = with_raising_client(:add_vocals, msg) { @handler.send(:submit_add_vocals, task, silent_api) }
    assert_equal :failed, result
    fresh = BackgroundTask.find(task.id)
    assert_equal 'failed', fresh.status
    assert_equal 'submit_rejected', fresh.result_hash['error']
    event = BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event').last
    refute_nil event, 'permanent rejection must emit agent_event'
    assert_match(/negativeTags is required/, event.params_hash['summary'])
  end

  def test_retryable_submit_error_counts_without_leaking_to_generic_error_classifier
    task = make_add_vocals_task
    error = SunoClient::SubmitError.new(430, 'throttled, wait 400 seconds')
    result = with_raising_client(:add_vocals, error) { @handler.send(:submit_add_vocals, task, silent_api) }
    assert_equal :pending, result
    fresh = BackgroundTask.find(task.id)
    assert_equal 'pending', fresh.status
    assert_equal 1, fresh.params_hash['submit_failures']
    assert_equal 0, BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event').count
  end
  # --- Generation failures are task-type aware (prod 2026-07-20..09-13) ---

  class NoticeApi
    attr_reader :texts
    def initialize; @texts = []; end
    def sendMessage(chat_id:, text:); @texts << text; OpenStruct.new(result: OpenStruct.new(message_id: 999)); end
  end

  def with_poll(result)
    stub = Object.new
    stub.define_singleton_method(:poll_once) { |_id| result }
    SunoClient.singleton_class.send(:alias_method, :__new_gen, :new)
    SunoClient.singleton_class.send(:define_method, :new) { stub }
    yield
  ensure
    SunoClient.singleton_class.send(:alias_method, :new, :__new_gen) rescue nil
    SunoClient.singleton_class.send(:remove_method, :__new_gen) rescue nil
  end

  def make_polling_task(type, **params)
    BackgroundTask.create!(task_type: type, chat_id: CHAT, max_attempts: 60, external_id: 'suno-job-1',
                           attempts: 42, params: { title: 'Остаться собой', user_uid: 1 }.merge(params).to_json)
  end

  GEN_FAIL = { generation_failed: true, error: 'Suno: GENERATE_AUDIO_FAILED' }.freeze

  def last_event
    BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event').last&.params_hash
  end

  def test_cover_generation_failure_fails_now_without_resubmit
    task = make_polling_task('suno_cover_audio', style: 'rhythm and blues', topic: 'про себя', lyrics: '')
    api = NoticeApi.new
    result = with_poll(GEN_FAIL) { @handler.send(:poll_and_deliver, task, api) }
    assert_equal :failed, result
    fresh = BackgroundTask.find(task.id)
    assert_equal 'failed', fresh.status
    assert_equal 'suno_source_rejected', fresh.result_hash['error']
    assert_nil fresh.params_hash['generation_retries'], 'an uploaded source is never blind-resubmitted'
    assert_equal ['Не удалось сделать кавер'], api.texts
    ev = last_event
    assert_equal 'cover_failed', ev['event_type']
    assert_match(/Кавер «Остаться собой» \(task ##{task.id}, режим auto/, ev['summary'])
    assert_match(/Стиль: rhythm and blues/, ev['summary'])
    assert_match(/GENERATE_AUDIO_FAILED/, ev['summary'])
  end

  def test_add_vocals_generation_failure_uses_its_own_notice_and_event
    task = make_polling_task('suno_add_vocals', theme: 'про море', style: 'soul')
    api = NoticeApi.new
    with_poll(GEN_FAIL) { @handler.send(:poll_and_deliver, task, api) }
    assert_equal ['Не удалось добавить вокал'], api.texts
    assert_equal 'add_vocals_failed', last_event['event_type']
  end

  def test_song_generation_failure_preserves_accepted_job_and_reports_detail
    [GEN_FAIL, { generation_failed: true, error: 'Suno [500]: worker crashed' }].each do |failure|
      task = make_polling_task('suno_generate', topic: 'про шефа', genre: 'pop', artist: '')
      assert_equal :failed, with_poll(failure) { @handler.call(task, silent_api) }
      assert_equal 'suno-job-1', task.reload.external_id
      assert_equal 'failed', task.status
      assert_equal 42, task.attempts
      assert_equal 0, task.retry_count
      assert_equal 'song_failed', last_event['event_type']
      assert_includes last_event['summary'], failure[:error]
    end
  end

  def test_empty_success_repolls_the_same_cover_revision
    task = make_polling_task('suno_cover_audio', revision_of_task_id: 3)
    accepted = task.external_id
    refute_nil accepted
    2.times { assert_equal :pending, with_poll(:retry) { @handler.call(task.reload, silent_api) } }
    assert_equal accepted, task.reload.external_id
  end

  def test_empty_success_keeps_polling_the_accepted_song_or_upload
    %w[suno_generate suno_cover_audio suno_add_vocals].each do |type|
      task = make_polling_task(type, style: 'jazz')
      2.times { assert_equal :pending, with_poll(:retry) { @handler.call(task.reload, silent_api) } }
      assert_equal 'suno-job-1', task.reload.external_id
      assert_equal 0, task.retry_count
    end
  end

  def test_empty_success_at_cap_times_out_without_clearing_provider_id
    task = make_polling_task('suno_generate', topic: 'x')
    task.update_columns(attempts: 59, max_attempts: 60)
    with_poll(:retry) { TaskRunner.new(silent_api).process_one(task.id) }
    assert_equal 'failed', task.reload.status
    assert_equal 'suno-job-1', task.external_id
    assert_equal 60, task.attempts
  end

  def test_no_retry_of_ambiguous_add_vocals_submit_or_untyped_error
    [Net::ReadTimeout.new, RuntimeError.new('Suno /api/v1/generate/add-vocals failed: code=430')].each do |error|
      task = make_add_vocals_task
      with_raising_client(:add_vocals, error) { assert_equal :failed, @handler.call(task, silent_api) }
      assert_equal 'submit_outcome_unknown', task.reload.result_hash['error']
      assert task.params_hash['submit_in_flight']
      assert_equal 1, BackgroundTask.where(parent_task_id: task.id, task_type: 'failure_notice').count
    end
  end

  def test_song_summary_topic_falls_back_past_empty_strings
    task = BackgroundTask.create!(task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
                                  params: { topic: '', request: nil, title: 'Про кота', genre: 'rock' }.to_json)
    @handler.send(:mark_failed_and_notify, task, silent_api, 'suno_failed')
    assert_match(/Тема: Про кота/, last_event['summary'])
  end

  def test_fresh_upload_url_prefers_file_id_and_falls_back
    TelegramFile.singleton_class.send(:alias_method, :__public_url_fresh, :public_url)
    returned = 'https://api.telegram.org/file/botX/music/new.mp3'
    TelegramFile.singleton_class.send(:define_method, :public_url) { |_api, _fid, chat_id: nil| returned }
    task = make_polling_task('suno_cover_audio', upload_url: 'https://old/expired.mp3', upload_file_id: 'FID')
    assert_equal 'https://api.telegram.org/file/botX/music/new.mp3', @handler.send(:fresh_upload_url, task, nil, task.params_hash)
    returned = nil
    assert_equal 'https://old/expired.mp3', @handler.send(:fresh_upload_url, task, nil, task.params_hash)
    legacy = make_polling_task('suno_cover_audio', upload_url: 'https://agent/link.mp3')
    assert_equal 'https://agent/link.mp3', @handler.send(:fresh_upload_url, legacy, nil, legacy.params_hash)
  ensure
    TelegramFile.singleton_class.send(:alias_method, :public_url, :__public_url_fresh) rescue nil
    TelegramFile.singleton_class.send(:remove_method, :__public_url_fresh) rescue nil
  end
end
