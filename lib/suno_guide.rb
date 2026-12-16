require 'concurrent-ruby'
require 'json'
require 'tmpdir'
require_relative 'suno_midi'

# Use the score as a Cover guide. Keep the entire stereo performance.
module SunoGuide
  module_function

  SCRIPT = File.expand_path('../bin/suno_guide.py', __dir__)
  LOCK = Mutex.new
  JOBS = {}

  WORKER = Concurrent::SingleThreadExecutor.new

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
        JOBS.delete(key)
        return job.value!
      end

      JOBS[key] = [Concurrent::Future.execute(executor: WORKER, &work), nil]
      nil
    end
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

  # The same normalized offsets locate phrases and dynamics in the guide.
  def cues(score, lyrics)
    lyrics = sung_text(lyrics.to_s)
    lines = lyrics.lines.map { |line| letters(line) }.reject(&:empty?)
    raise ArgumentError, 'Для вокального образца нужен текст песни.' if lines.empty?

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
    # matches the end of "Страна" and misplaces the cue.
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

  # A phrase starts on its assigned bar. Split a shared bar in proportion
  # to the text of its lines, before any provider audio exists.
  def prepare(score, lyrics)
    guide = SunoMidi.performance(score)
    points = cues(score, lyrics).map { |offset, bar| [offset, guide[:bars].fetch(bar)] }
    points << [letters(sung_text(lyrics)).size, guide[:duration]]
    time = lambda do |offset|
      (left, start), (right, finish) = points.each_cons(2).find { |a, b| offset.between?(a.first, b.first) }
      start + (finish - start) * (offset - left).fdiv(right - left)
    end
    guide[:levels] = score.fetch('midi_dynamics', []).map do |first, last, from, to|
      [time.call(first), time.call(last), from, to]
    end
    guide
  end

  def run(score)
    Dir.mktmpdir('suno-guide') do |dir|
      File.write(File.join(dir, 'score.json'), JSON.generate(score))
      env = { 'OPENBLAS_NUM_THREADS' => '1' }
      pid = Process.spawn(env, 'python3', SCRIPT, chdir: dir, pgroup: true, out: File::NULL, err: File::NULL)
      waiter = Process.detach(pid)
      unless waiter.join(60)
        Process.kill('KILL', -pid) rescue nil
        raise 'Guide rendering timed out'
      end
      raise 'Guide rendering failed' unless waiter.value.success?

      File.binread(File.join(dir, 'backing.mp3'))
    end
  end
end
