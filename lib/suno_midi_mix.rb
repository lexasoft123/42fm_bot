require 'concurrent-ruby'
require 'json'
require 'tmpdir'
require_relative 'suno_midi'

# Only the voice is stretched. Both takes use the same local score as the
# uploaded Cover reference, even if a restart loses the temporary audio.
module SunoMidiMix
  module_function

  SCRIPT = File.expand_path('../bin/suno_mix.py', __dir__)
  class FetchError < StandardError; end
  # CPU-only separation of two eight-minute takes can exceed the
  # ordinary provider poll window on a VM without AVX.
  MIX_TIMEOUT = 2400
  LOCK = Mutex.new
  JOBS = {}

  # Limit CPU work to one job. Retain the mixed pair across Telegram
  # retries. After a restart the cached Cover clips are enough to rebuild.
  def poll(key, &work)
    LOCK.synchronize do
      JOBS.delete_if { |_, (job, started)| job.complete? && started < Time.now - MIX_TIMEOUT - 600 }
      if (job = JOBS[key]&.first)
        return unless job.complete?
        JOBS.delete(key) if key.last == :render || job.rejected?
        return job.value!
      end
      return if JOBS.values.any? { |job, _| !job.complete? }

      JOBS[key] = [Concurrent::Future.execute(&work), Time.now]
      nil
    end
  end

  def release(task_id)
    LOCK.synchronize { JOBS.delete([task_id, :mix]) }
  end

  def letters(text)
    text.gsub(/\[[^\]]*\]/, '').downcase.tr('ё', 'е').gsub(/[^\p{L}\p{N}]/, '')
  end

  # Offsets are measured in normalized characters because Suno splits stressed
  # Russian words into multiple alignedWords with no intervening space.
  def cues(score, lyrics)
    lines = lyrics.to_s.lines.map { |line| letters(line) }.reject(&:empty?)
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

  def timing(words, lyrics, points, bars)
    text = +''
    spans = {}
    ends = {}
    words.each do |word|
      token = letters(word.fetch('word'))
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
    raise 'Cover lyrics differ from the score' unless text == letters(lyrics)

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
      env = { 'OMP_NUM_THREADS' => '3', 'OPENBLAS_NUM_THREADS' => '1', 'HF_HUB_OFFLINE' => '1' }
      pid = Process.spawn(env, 'python3', SCRIPT, chdir: dir, pgroup: true, out: File::NULL, err: File::NULL)
      waiter = Process.detach(pid)
      unless waiter.join(sources.empty? ? 60 : MIX_TIMEOUT)
        Process.kill('KILL', -pid) rescue nil
        raise 'Audio processing timed out'
      end
      raise 'Audio processing failed' unless waiter.value.success?

      return File.binread(File.join(dir, 'backing.mp3')) if sources.empty?
      sources.each_index.map { |i| File.binread(File.join(dir, "mix#{i}.mp3")) }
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
    timing_maps = takes.map do |clip|
      words = fetch { client.aligned_words(task_id, clip.fetch('audio_id')) }
      timing(words, lyrics, points, performance.fetch(:bars))
    end
    sources = takes.map do |clip|
      url = clip.fetch('audio_url')
      raise 'Missing Cover URL' unless url.to_s.start_with?('https://')
      response = fetch { HTTParty.get(url, timeout: 45, no_follow: true) }
      raise FetchError, 'Cover download failed' unless response.code == 200 && response.body.bytesize.between?(1, 25_000_000)
      response.body
    end
    run(performance.merge(takes: timing_maps), sources: sources)
  end
end
