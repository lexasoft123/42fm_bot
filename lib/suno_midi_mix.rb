require 'concurrent-ruby'
require 'json'
require 'tmpdir'
require_relative 'suno_midi'

# Use the score as a Cover guide. Keep the entire stereo performance.
module SunoMidiMix
  module_function

  SCRIPT = File.expand_path('../bin/suno_mix.py', __dir__)
  class FetchError < StandardError; end
  MIX_TIMEOUT = 720
  LOCK = Mutex.new
  JOBS = {}

  # One worker per stage so a long stereo edit cannot block score uploads.
  # Keep a completed pair until the Telegram receipt is durable.
  WORKERS = %i[render mix].to_h { |stage| [stage, Concurrent::SingleThreadExecutor.new] }

  def poll(key, &work)
    LOCK.synchronize do
      now = Time.now
      JOBS.delete_if do |_, entry|
        # Start retention on observing completion, never while queued.
        entry.first.complete? && (entry[1] ||= now) < now - 600
      end
      if (job = JOBS[key]&.first)
        return :waiting if job.pending?
        return unless job.complete?
        JOBS.delete(key) if key.last == :render || job.rejected?
        return job.value!
      end

      JOBS[key] = [Concurrent::Future.execute(executor: WORKERS.fetch(key.last), &work), nil]
      nil
    end
  end

  def release(task_id)
    LOCK.synchronize { JOBS.delete([task_id, :mix]) }
  end

  DIRECTIONS = /\[[^\]]*\]|^[ \t]*\([^()\n]*\)[ \t]*\r?$/

  def sung_text(text)
    text.gsub(DIRECTIONS, '')
  end

  def sung_lines(text)
    sung_text(text).lines.map(&:strip).reject { |line| letters(line).empty? }
  end

  def syllables(text)
    [text.scan(/[аеёиоуыэюя]|[aeiouy]+/i).size, 1].max
  end

  def letters(text)
    text.gsub(/\[[^\]]*\]/, '').downcase.tr('ё', 'е').gsub(/[^\p{L}\p{N}]/, '')
  end

  # Offsets are measured in normalized characters because Suno splits stressed
  # Russian words into multiple alignedWords with no intervening space.
  def cues(score, lyrics)
    lyrics = sung_text(lyrics.to_s)
    lines = lyrics.lines.map { |line| letters(line) }.reject(&:empty?)
    raise ArgumentError, 'Для сведения нужен текст песни.' if lines.empty?

    count = score.fetch('midi_bars').length
    markers = score['midi_cues'] || []
    raise ArgumentError, 'Нужно до 128 привязок к тактам.' unless markers.is_a?(Array) && markers.size <= 128
    if markers.empty?
      offset = 0
      return lines.each_with_index.filter_map do |line, index|
        bar = index * count / lines.size
        point = [offset, bar] if index.zero? || bar > (index - 1) * count / lines.size
        offset += line.size
        point
      end
    end

    # Match whole words before removing spaces. Otherwise "На" also
    # matches the end of "Страна" and produces a mid-syllable cut.
    tokens = ->(s) { s.gsub(/\[[^\]]*\]/, '').scan(/[\p{L}\p{N}][\p{L}\p{N}\p{M}]*/).map { |w| letters(w) } }
    words = tokens.call(lyrics)
    cursor = 0
    points = []
    markers.each do |marker|
      match = /\A(\d{1,3})\s+(.+)\z/.match(marker.to_s.strip)
      bar = match && match[1].to_i - 1
      phrase = match ? tokens.call(match[2]) : []
      index = (cursor...words.size).find { |i| words[i, phrase.size] == phrase } unless phrase.empty?
      unless match && !phrase.empty? && index && bar.between?(0, count - 1) && (points.empty? || bar > points.last.last)
        raise ArgumentError, 'Проверь midi_cues. Нужны номера тактов по возрастанию и точные фразы из текста по порядку.'
      end
      points << [words.take(index).sum(&:size), bar]
      cursor = index + phrase.size
    end
    if points.first.first.positive?
      raise ArgumentError, 'Первый такт уже занят. Укажи начало текста.' if points.first.last.zero?
      points.unshift([0, 0])
    end
    points
  end

  LEVELS = %w[pp p mp mf f ff].freeze

  # Use text offsets, so dynamics survive shared bars and repeated refrains.
  def dynamics(spans, phrases)
    raise ArgumentError unless spans.is_a?(Array) && spans.size <= 64
    ends = [0]
    phrases.each { |phrase| ends << ends.last + letters(phrase).size }
    previous = 0
    spans.map do |span|
      raise ArgumentError unless span.is_a?(Hash)
      first, last, from, to = span.values_at('first', 'last', 'from', 'to')
      unless first.is_a?(Integer) && last.is_a?(Integer) && previous < first && first <= last &&
             last <= phrases.size && LEVELS.include?(from) && LEVELS.include?(to)
        raise ArgumentError, 'Invalid dynamics'
      end
      previous = last
      [ends[first - 1], ends[last], from, to]
    end
  end

  def timing(words, lyrics, points, bars, dynamics: [], levels: [])
    text = +''
    spans = {}
    ends = {}
    # Suno splits multi-word section labels across timestamp entries.
    # Mask them in the complete transcript, preserving each token boundary.
    transcript = words.map { |word| word.fetch('word') }.join
    transcript = transcript.gsub(DIRECTIONS) { |label| ' ' * label.size }
    words.each do |word|
      token = letters(transcript.slice!(0, word.fetch('word').size))
      next if token.empty?
      start, finish = word.values_at('startS', 'endS')
      unless word['success'] && start.is_a?(Numeric) && finish.is_a?(Numeric) &&
             start.between?(0, 481) && finish.between?(start, 481)
        raise 'Invalid Suno timing'
      end
      spans[text.length] = start
      text << token
      ends[text.length] = finish
    end
    raise 'Cover lyrics differ from the score' unless text == letters(sung_text(lyrics))

    dynamics.each do |first, last, from, to|
      finish = ends.fetch(last)
      finish = [finish, spans[last]].min if spans[last]
      levels << [spans.fetch(first), finish, from, to]
    end

    points.each_with_index.map do |(offset, bar), i|
      left = spans.fetch(offset)
      right = ends.fetch(points[i + 1]&.first || text.size)
      right = [right, spans.fetch(points[i + 1].first)].min if points[i + 1]
      [left, right, bars.fetch(bar)]
    end
  end

  def run(score, sources: [])
    Dir.mktmpdir('suno-mix') do |dir|
      File.write(File.join(dir, 'score.json'), JSON.generate(score))
      sources.each_with_index { |bytes, i| File.binwrite(File.join(dir, "source#{i}.mp3"), bytes) }
      env = { 'OPENBLAS_NUM_THREADS' => '1' }
      pid = Process.spawn(env, 'python3', SCRIPT, chdir: dir, pgroup: true, out: File::NULL, err: File::NULL)
      waiter = Process.detach(pid)
      unless waiter.join(sources.empty? ? 60 : MIX_TIMEOUT)
        Process.kill('KILL', -pid) rescue nil
        raise 'Audio processing timed out'
      end
      raise 'Audio processing failed' unless waiter.value.success?

      return File.binread(File.join(dir, 'backing.mp3')) if sources.empty?
      durations = JSON.parse(File.read(File.join(dir, 'lengths.json')))
      sources.each_index.map do |i|
        { audio: File.binread(File.join(dir, "mix#{i}.mp3")), duration: durations.fetch(i) }
      end
    end
  end

  def fetch
    yield
  rescue StandardError => e
    raise FetchError, e.class.name
  end

  def build(task_id, params)
    score = params.fetch('midi')
    lyrics = params.fetch('lyrics')
    points = cues(score, lyrics)
    performance = SunoMidi.performance(score)
    takes = params.fetch('delivery_result')
    raise 'Expected two Cover takes' unless takes.size == 2

    client = SunoClient.new
    levels = []
    timing_maps = takes.map do |clip|
      words = fetch { client.aligned_words(task_id, clip.fetch('audio_id')) }
      levels << []
      timing(words, lyrics, points, performance.fetch(:bars),
             dynamics: score.fetch('midi_dynamics', []), levels: levels.last)
    end
    sources = takes.map do |clip|
      url = clip.fetch('audio_url')
      raise 'Missing Cover URL' unless url.to_s.start_with?('https://')
      response = fetch { HTTParty.get(url, timeout: 45, no_follow: true) }
      raise FetchError, 'Cover download failed' unless response.code == 200 && response.body.bytesize.between?(1, 25_000_000)
      response.body
    end
    run(performance.merge(takes: timing_maps, levels: levels,
                          dynamics_primary: params['vocal_timing'] == 'dynamics'), sources: sources)
  end
end
