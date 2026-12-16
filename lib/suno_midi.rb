# Tempo is always in quarter notes per minute. Unmarked notes use the
# denominator of the bar, explicit durations are fractions of a whole note.
class SunoMidi
  MODELS = %w[V6_1 V6_1_WILD V6_WILD].freeze
  PPQ = 480
  NOTES = { 'C' => 0, 'D' => 2, 'E' => 4, 'F' => 5, 'G' => 7, 'A' => 9, 'B' => 11 }.freeze
  FORMAT = 'MIDI: укажи размер, группировку, аккорд и мелодию на полный такт, например 4/4 2+2 - | C4:3/8 D4:1/8 -:1/2'.freeze

  # Constrain spelling at generation time. The parser still checks the
  # actual meter, timing, note range and duration before rendering.
  PITCH = '[A-G][#b]?[0-8]'.freeze
  STEP = "(#{PITCH}|-)(:[1-9][0-9]*/[1-9][0-9]*)?".freeze
  BAR_PATTERN = "^(@[0-9]+ )?[1-9][0-9]?/(2|4|8|16) [0-9]+([+][0-9]+)* (#{PITCH}(,#{PITCH})*( [|] #{STEP}( #{STEP})*)?|- [|] #{STEP}( #{STEP})*)$".freeze

  def self.render(score)
    new(score).render
  end

  # Use the same parsed events for the local audio render and the MIDI file.
  def self.performance(score, brief = nil)
    new(score, mix: true).performance(brief)
  end

  def performance(brief = nil)
    @meters = []
    @tempos = []
    @lengths = []
    @rest_lengths = []
    @notes = []
    @starts = []
    @grid = []
    @written = []
    @rests = []
    @seconds = 0.0
    render
    raise ArgumentError, 'Длина MIDI для сведения — от 6 до 480 секунд.' unless @seconds.between?(5.999, 480.001)
    check_requirements(brief) if brief

    { notes: @notes, bars: @starts, grid: @grid, written: @written, rests: @rests, duration: @seconds }
  end

  def initialize(score, mix: false)
    @bars = score['midi_bars']
    @bpm = score['midi_bpm']
    limit = mix ? 256 : 64
    raise ArgumentError, "MIDI: укажи от 1 до #{limit} тактов." unless @bars.is_a?(Array) && @bars.size.between?(1, limit)
    @track = ''.b
    @tick = @last = 0
  end

  def render
    tempo(@bpm)
    @bars.each_with_index do |bar, index|
      write_bar(bar)
    rescue ArgumentError => error
      raise ArgumentError, "Такт #{index + 1}. #{error.message}"
    end
    raise ArgumentError, 'MIDI: нужна хотя бы одна нота.' unless @pitched

    event(@tick, 255, 47, 0)
    'MThd'.b + [6, 0, 1, PPQ].pack('Nnnn') + 'MTrk'.b + [@track.bytesize].pack('N') + @track
  end

  private

  # Check the effective changes, not repeated @tempo markers. Keep note
  # fractions out of the list of meters unless the brief asks for meters.
  def check_requirements(brief)
    kind = brief['vocal_timing']
    text = brief['music_requirements'].to_s
    count = brief['score_bars']
    raise ArgumentError, 'Wrong bar count' if count && @bars.size != count

    # A dotted quarter and a 3/8 meter share the same notation. Prefer
    # explicit note labels and check unambiguous fractions across all modes.
    meters = []
    durations = []
    rests = []
    text.scan(%r{\b(?:[1-9]|1[0-6])/(?:1|2|4|8|16|32)\b}) do |fraction|
      match = Regexp.last_match
      before = match.pre_match
      after = match.post_match
      if before.match?(/(?:\brest|пауза)[\s:(=]*\z/i) || after.match?(/\A[\s)]*(?:rest\b|пауз)/i)
        rests << Rational(fraction)
      elsif fraction.start_with?('1/') ||
            (fraction.start_with?('3/') && ((kind == 'note_lengths' && !@meters.include?(fraction)) ||
             before.match?(/(?:dotted\s+\w+|note(?: value)?|длительность|нота|с точкой)[\s:(=]*\z/i) ||
             after.match?(/\A[\s)]*(?:dotted|note\b|с точкой)/i)))
        durations << Rational(fraction)
      else
        meters << fraction
      end
    end
    tempos = text.scan(/\b(\d{2,3}(?:\.\d+)?)\s*bpm\b/i).flatten.map(&:to_f).uniq
    slow = text.match?(/\b(?:ritenuto|ritardando|ритенуто|ритардандо)\b/i)
    raise ArgumentError, 'Missing meter change' if kind == 'meter_change' && @meters.size < 2
    raise ArgumentError, 'Missing requested meter' unless (meters - @meters).empty?
    raise ArgumentError, 'Missing tempo change' if kind == 'tempo_change' && @tempos.size < 2
    raise ArgumentError, 'Missing requested tempo' unless (tempos - @tempos).empty?
    raise ArgumentError, 'Missing slowdown' if slow && !@tempos.each_cons(2).any? { |a, b| b < a }
    raise ArgumentError, 'Missing rest values' unless (rests - @rest_lengths).empty?
    if (kind == 'note_lengths' && @lengths.empty? && rests.empty?) || !(durations - @lengths).empty?
      raise ArgumentError, 'Missing note values'
    end
  end

  def event(tick, *bytes)
    # A time signature starts every bar, so no delta exceeds 16 half notes.
    delta = tick - @last
    @track << (128 | (delta >> 7)) if delta >= 128
    @track << (delta & 127) << bytes.pack('C*')
    @last = tick
  end

  def tempo(bpm)
    unless bpm.is_a?(Numeric) && bpm.between?(20, 400)
      raise ArgumentError, 'MIDI: темп в четвертях в минуту должен быть от 20 до 400.'
    end
    @tempo = bpm.to_f
    micros = (60_000_000.0 / bpm).round
    @tick_seconds = micros / 1_000_000.0 / PPQ
    event(@tick, 255, 81, 3, micros >> 16, (micros >> 8) & 255, micros & 255)
  end

  def note(token)
    match = /\A([A-G])([#b♯♭]?)([0-8])\z/.match(token)
    raise ArgumentError, 'MIDI: нужны ноты с октавами. Распиши аккорд по нотам (Am → A3,C4,E4).' unless match
    accidental = { '#' => 1, '♯' => 1, 'b' => -1, '♭' => -1 }.fetch(match[2], 0)
    12 * (1 + match[3].to_i) + NOTES.fetch(match[1]) + accidental
  end

  def duration(token, step)
    return step unless token

    fraction = %r{\A([1-9]\d{0,3})/([1-9]\d{0,3})\z}.match(token)
    raise ArgumentError, FORMAT unless fraction
    ticks, remainder = (4 * PPQ * fraction[1].to_i).divmod(fraction[2].to_i)
    raise ArgumentError, FORMAT unless remainder.zero?
    ticks
  end

  def write_bar(bar)
    raise ArgumentError, FORMAT unless bar.is_a?(String) && bar.bytesize <= 240
    bar = bar.strip.sub(/\A@?(\d{1,3}(?:\.\d+)?)\s+/) do
      tempo(Regexp.last_match(1).to_f)
      ''
    end
    match = %r{\A([1-9]\d?)/(2|4|8|16)\s+([1-9]\d?(?:\+[1-9]\d?)*)\s+([^\s|]+)(?:\s*\|\s*(.+))?\z}.match(bar)
    raise ArgumentError, FORMAT unless match
    count, unit = match[1].to_i, match[2].to_i
    if @notes
      meter = "#{count}/#{unit}"
      @meters << meter if @meters.last != meter
      @tempos << @tempo if @tempos.last != @tempo
    end
    groups = match[3].split('+').map(&:to_i)
    chord = match[4] == '-' ? [] : match[4].split(',', -1).map { |token| note(token) }
    melody = match[5].to_s.split
    raise ArgumentError, FORMAT unless count <= 16 && chord.size <= 8 && chord.uniq == chord
    unless groups.sum == count
      raise ArgumentError, "MIDI: сумма групп должна быть #{count}. Если группировка не задана, напиши #{count}/#{unit} #{count} перед аккордом."
    end
    raise ArgumentError, FORMAT if chord.empty? && melody.empty?

    event(@tick, 255, 88, 4, count, unit.bit_length - 1, 24, 8)
    step = PPQ * 4 / unit
    length = count * step
    events = Hash.new { |hash, time| hash[time] = [] }
    chord.each do |pitch|
      events[0] << [144, pitch, 72]
      events[length] << [128, pitch, 0]
    end
    offset = 0
    rests = []
    melody.each do |token|
      name, value = token.split(':', 2)
      finish = offset + duration(value, step)
      if @notes && value
        lengths = name == '-' ? @rest_lengths : @lengths
        lengths << Rational(finish - offset, 4 * PPQ)
      end
      if name == '-'
        rests << (offset...finish)
      else
        pitch = note(name)
        events[offset] << [145, pitch, 86]
        events[finish] << [129, pitch, 0]
      end
      offset = finish
    end
    unless melody.empty? || offset == length
      raise ArgumentError, "MIDI: сумма длительностей #{Rational(offset, 4 * PPQ)} вместо #{count}/#{unit}. " \
                           'Четверть с точкой = 3/8, половинная с точкой = 3/4.'
    end
    @pitched ||= events.any?

    @grid << [@tempo, unit, groups.dup] if @notes
    accent = 0
    count.times do |i|
      strength = i == accent ? 92 : 36
      accent += groups.shift if i == accent
      start = i * step
      rest = rests.find { |span| span.end > start } if chord.empty?
      next if rest && rest.begin <= start

      finish = start + step
      finish = rest.begin if rest && rest.begin < finish
      events[start] << [153, 37, strength]
      events[finish] << [137, 37, 0]
    end
    events.keys.sort.each do |time|
      events[time].each { |bytes| event(@tick + time, *bytes) }
    end
    if @notes
      @written << @starts.size if melody.any?
      if chord.empty?
        rests.each { |r| @rests << [@starts.size, r.begin * @tick_seconds, r.end * @tick_seconds] }
      end
      @starts << @seconds
      active = {}
      events.keys.sort.each do |time|
        events[time].each do |status, pitch, velocity|
          key = [status & 15, pitch]
          if velocity.positive?
            active[key] = [time, velocity]
          else
            start, strength = active.delete(key)
            @notes << [@seconds + start * @tick_seconds, (time - start) * @tick_seconds, key.first, pitch, strength]
          end
        end
      end
      @seconds += length * @tick_seconds
    end
    @tick += length
  end
end
