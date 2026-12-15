# A compact score for Suno's MIDI reference input. The denominator defines
# one step, while tempo is always in quarter notes per minute (MIDI convention).
class SunoMidi
  MODELS = %w[V6_1 V6_1_WILD V6_WILD].freeze
  PPQ = 480
  NOTES = { 'C' => 0, 'D' => 2, 'E' => 4, 'F' => 5, 'G' => 7, 'A' => 9, 'B' => 11 }.freeze
  FORMAT = 'MIDI: укажи размер, группировку, аккорд и при желании мелодию по долям, например 5/4 3+2 D3,F3,A3,C4 | D4 E4 F4 A4 C5'.freeze

  def self.render(score)
    new(score).render
  end

  def initialize(score)
    @bars = score['midi_bars']
    @bpm = score['midi_bpm']
    raise ArgumentError, 'MIDI: укажи от 1 до 64 тактов.' unless @bars.is_a?(Array) && @bars.size.between?(1, 64)
    unless @bpm.is_a?(Numeric) && @bpm.between?(20, 400)
      raise ArgumentError, 'MIDI: темп в четвертях в минуту должен быть от 20 до 400.'
    end
    @track = ''.b
  end

  def render
    tempo = (60_000_000.0 / @bpm).round
    @track << "\x00\xff\x51\x03".b << [tempo].pack('N').byteslice(1, 3)
    @bars.each { |bar| write_bar(bar) }
    @track << "\x00\xff\x2f\x00".b
    'MThd'.b + [6, 0, 1, PPQ].pack('Nnnn') + 'MTrk'.b + [@track.bytesize].pack('N') + @track
  end

  private

  def note(token)
    match = /\A([A-G])([#b♯♭]?)([0-8])\z/.match(token)
    raise ArgumentError, FORMAT unless match
    accidental = { '#' => 1, '♯' => 1, 'b' => -1, '♭' => -1 }.fetch(match[2], 0)
    12 * (1 + match[3].to_i) + NOTES.fetch(match[1]) + accidental
  end

  def write_bar(bar)
    raise ArgumentError, FORMAT unless bar.is_a?(String) && bar.bytesize <= 240
    match = %r{\A([1-9]\d?)/(2|4|8|16)\s+([1-9]\d?(?:\+[1-9]\d?)*)\s+([^\s|]+)(?:\s*\|\s*(.+))?\z}.match(bar.strip)
    raise ArgumentError, FORMAT unless match
    count, unit = match[1].to_i, match[2].to_i
    groups = match[3].split('+').map(&:to_i)
    chord = match[4] == '-' ? [] : match[4].split(',', -1).map { |token| note(token) }
    melody = match[5].to_s.split
    raise ArgumentError, FORMAT unless count <= 16 && groups.sum == count && chord.size <= 8 && chord.uniq == chord
    raise ArgumentError, FORMAT unless melody.empty? || melody.size == count
    raise ArgumentError, FORMAT if chord.empty? && melody.all? { |token| token == '-' }

    @track << [0, 255, 88, 4, count, unit.bit_length - 1, 24, 8].pack('C*')
    ticks = PPQ * 4 / unit
    accents = [0]
    groups.each { |group| accents << accents.last + group }
    count.times do |step|
      # An unpitched click marks subdivision groups even without a melody.
      events = [[9, 37, accents.include?(step) ? 92 : 36]]
      if melody[step] && melody[step] != '-'
        events << [1, note(melody[step]), 86]
      end
      chord.each { |pitch| @track << [0, 144, pitch, 72].pack('C*') } if step.zero?
      events.each { |channel, pitch, volume| @track << [0, 144 + channel, pitch, volume].pack('C*') }
      # All step lengths are below 16384 ticks, so at most two VLQ bytes.
      @track << (128 | (ticks >> 7)) if ticks >= 128
      @track << (ticks & 127)
      events.each_with_index do |(channel, pitch, _), index|
        @track << 0 unless index.zero?
        @track << [128 + channel, pitch, 0].pack('C*')
      end
    end
    chord.each { |pitch| @track << [0, 128, pitch, 0].pack('C*') }
  end
end
