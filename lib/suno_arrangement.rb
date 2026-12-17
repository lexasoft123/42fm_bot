require_relative 'suno_midi'
require_relative 'suno_guide'

module SunoArrangement
  module_function

  # Musical notation is ordered, case-sensitive data. Only generated additions
  # are disposable. Match each locked dimension against optional tags separately.
  MAX_STYLE_LENGTH = 1000
  DIMENSIONS = [
    /\d\s*bpm\b|\b(?:bpm|tempo|quarter notes? per minute|allegro|adagio|fast|slow|midtempo|largo|presto)\b|темп|уд\/мин/i,
    %r{\b\d{1,2}\s*/\s*(?:2|4|8|16)\b|time signature|waltz|размер}i,
    /\b(?:key|chords?|harmony|progression|major|minor|dorian|phrygian|mixolydian|lydian|ionian|aeolian|locrian|[a-g][#♯b♭]?(?:m|maj|min|dim|aug|sus)?\d*)\b|дорий|тональност|мажор|минор/i
  ].freeze
  MALE_RANGES = [/\bbaritone\b(?![ -](?:sax|guitar))|баритон(?![ -]сакс)/i,
                 /\btenor\b(?![ -]sax)|тенор(?![ -]сакс)/i, /\bbass (?:voice|vocals?)\b/i].freeze
  FEMALE_RANGES = [/\b(?:contralto|alto)\b(?![ -]sax)|контральто/i,
                   /\bsoprano\b(?![ -]sax)|сопрано/i].freeze
  MALE = Regexp.union(/\bmale\b|мужск/i, *MALE_RANGES)
  FEMALE = Regexp.union(/\bfemale\b|женск/i, *FEMALE_RANGES)
  ENSEMBLE = /\b(?:duets?|choir|choral)\b|дуэт|\bхор\b/i
  VOCALS = Regexp.union(MALE, FEMALE, ENSEMBLE, /\b(?:vocals?|voices?|singers?|instrumental)\b|вокал|голос/i)
  WEIGHTS = %w[style_weight weirdness_constraint].freeze
  CONTROLS = (WEIGHTS + %w[variety vocal_gender]).freeze
  PRESET = { 'style_weight' => 0.85, 'weirdness_constraint' => 0.25, 'variety' => 0 }.freeze

  SOLFEGE = %w[до ре ми фа соль ля си].zip(%w[C D E F G A B]).to_h.freeze
  ACCIDENTALS = { 'диез' => '#', 'sharp' => '#', '♯' => '#', '#' => '#',
                  'бемоль' => 'b', 'flat' => 'b', '♭' => 'b', 'b' => 'b' }.freeze
  KEY_NAME = /\b(до|ре|ми|фа|соль|ля|си|[a-g])(?:[ -]?(диез|бемоль|sharp|flat|[#♯♭b]))?[ -]+(минор[ае]?|мажор[ае]?|minor|major)\b/i
  KEY_CUE = /(?:\b(?:в|in|in the key of)\s+|\b(?:тональность|тональности|key)\s*[:=]?\s*)\z/i

  STYLE_HEADER = /\A[ \t]*(?:style(?: of music)?|стиль(?: музыки)?)[ \t]*[:：][ \t]*/i
  LYRICS_HEADER = /\A[ \t]*(?:\[|(?:
    lyrics|текст(?:\s+песни)?|слова(?:\s+песни)?|
    intro|outro|verse|(?:pre[- ]?|post[- ]?)?chorus|bridge|hook|куплет|припев|бридж|интро|аутро
  )\s*(?:\d+\s*)?[:：])/ix
  FIELD_HEADER = /\A[ \t]*(?:
    title|название|theme|тема|genre|жанр|artist|исполнитель|model|модель|prompt|промпт|
    negative[ _-]?tags|exclude[ _-]?styles?|исключения|негативные\s+теги|
    style_?weight|weirdness_?constraint|variety|vocal_?gender|max_?mode
  )\s*[:：]/ix

  # Read the original field, never an agent's abridged copy. A second style
  # header may describe a different track, so leave ambiguous briefs to routing.
  def explicit_style(args, request, followup)
    [followup, request].compact.uniq.each do |text|
      %w[lyrics chorus].each do |field|
        value = args[field]
        text = text.sub(/^[ \t]*#{Regexp.escape(value)}[ \t]*\r?$/, "\n") if value.is_a?(String) && value.present?
      end
      lines = text.lines.take_while { |line| !line.match?(LYRICS_HEADER) }
      headers = lines.each_index.select { |i| lines[i].match?(STYLE_HEADER) }
      next if headers.empty?
      return unless headers.one?

      block = lines.drop(headers.first)
      block[0] = block[0].sub(STYLE_HEADER, '')
      block.shift if block.first.strip.empty?
      literal = block.take_while { |line| line.present? && !line.match?(FIELD_HEADER) }.join.strip
      return style_text(literal, args['artist']).strip.presence
    end
    nil
  end

  # Recover an omitted explicit key from the user's words, never the generated
  # title or theme. A follow-up changing the key takes precedence over its source.
  def requirements(args, request, followup)
    supplied = restore_cadence(request, args['music_requirements'].to_s)
    return supplied if supplied.match?(/\b(?:major|minor|dorian|phrygian|mixolydian|lydian|ionian|aeolian|locrian|[a-g][#♯b♭]?m)\b|мажор|минор/i)

    [followup, request].compact.uniq.each do |text|
      %w[lyrics chorus].each do |field|
        text = text.gsub(args[field], '') if args[field].is_a?(String) && !args[field].empty?
      end
      text = text.gsub(/«[^»]*»|"[^"]*"|“[^”]*”/, '')
      key = KEY_NAME.match(text)
      next unless key
      cue = KEY_CUE.match(key.pre_match)
      return supplied unless cue && !key.post_match.match?(KEY_NAME)
      return supplied if cue.pre_match.match?(/\b(?:не|без|not|avoid|never|instead of|don't)\s*\z/i)
      # "In a major city" describes a topic. Uppercase A is unambiguous.
      return supplied if key[1] == 'a' && !key[2] && key.post_match.match?(/\A\s+[[:alpha:]]/)

      note, accidental, mode = key.captures.map { |value| value.to_s.downcase }
      root = SOLFEGE.fetch(note, note.upcase) + ACCIDENTALS.fetch(accidental, '')
      quality = mode.start_with?('минор', 'minor') ? 'minor' : 'major'
      return ["#{root} #{quality}", supplied.presence].compact.join(', ')
    end
    supplied
  end

  # A router may describe a five-chord cadence as a four-bar loop and
  # omit the return to tonic. Repair only unambiguous truncated prefixes.
  CHORD = %r{(?<![[:alnum:]])[A-G][#♯b♭]?(?:maj|min|dim|aug|sus|m)?\d*(?:/[A-G][#♯b♭]?)?(?![[:alnum:]])}
  SEQUENCE = /#{CHORD}(?:[ \t]*[,|→–—-][ \t]*#{CHORD}){2,}/

  def restore_cadence(request, requirements)
    source = request.scan(SEQUENCE).uniq
    return requirements unless source.one?

    chords = source.first.scan(CHORD)
    return requirements unless chords.first == chords.last

    # Only repair a plain final list. A duration or other annotation can
    # interrupt a complete progression and make a prefix look incomplete.
    return requirements unless requirements.scan(SEQUENCE).one?

    requirements.sub(/(?:\A|(?<=[,:;]))\s*\K(?i:\d+-bar chord loop:\s*)?#{SEQUENCE}(?=\.?\s*\z)/) do |phrase|
      notes = phrase.scan(CHORD)
      notes == chords[0...-1] ? source.first : phrase
    end
  end

  def options(args, instrumental:)
    controls = args.slice(*CONTROLS).compact
    controls.delete('vocal_gender') if instrumental || controls['vocal_gender'] == ''
    if args['score_cover'] == true
      raise ArgumentError, 'Для кавера по партитуре нужен вокал без variety.' if instrumental || controls.key?('variety')
    elsif args.slice('midi_bars', 'midi_bpm').compact.any?
      if args['max_mode'] == true || controls.any?
        raise ArgumentError, 'MIDI несовместим с Max Mode, vocal_gender, style_weight, weirdness_constraint и variety.'
      end
      score = args.slice('midi_bars', 'midi_bpm')
      SunoMidi.render(score)
      return { 'midi' => score }
    end

    WEIGHTS.each do |name|
      value = controls[name]
      next unless controls.key?(name)
      unless value.is_a?(Numeric) && value.between?(0, 1) && value.round(2) == value
        raise ArgumentError, "#{name}: число от 0 до 1, максимум два знака после запятой."
      end
    end
    if controls.key?('variety') && !(controls['variety'].is_a?(Integer) && controls['variety'].between?(0, 4))
      raise ArgumentError, 'variety: целое число от 0 до 4.'
    end
    if controls.key?('vocal_gender') && !%w[m f].include?(controls['vocal_gender'])
      raise ArgumentError, 'vocal_gender: m или f.'
    end
    return { 'score_cover' => true, 'controls' => controls } if args['score_cover'] == true

    requirements = args['music_requirements'].to_s
    controls = PRESET.merge(controls) unless requirements.strip.empty?
    controls.empty? ? {} : { 'controls' => controls }
  end

  def required_style(requirements, instrumental:)
    [instrumental ? 'instrumental' : nil, requirements.to_s.strip].compact.reject(&:empty?).join(', ')
  end

  # Both the literal brief and generated tags can contain the reference
  # artist, even when the other source has correctly described the sound.
  CONTROL_ASSIGNMENT = /(?:\{\s*)?["']?\b(?:style_?weight|weirdness_?constraint|variety|vocal_?gender)["']?\s*[:=]\s*["']?(?:\d+(?:\.\d+)?|male|female|m|f)\b["']?(?:\s*\})?/i

  def style_text(text, artist)
    cleaned = text.to_s.gsub(CONTROL_ASSIGNMENT, '')
    artist.to_s.split(/\s*[,;]\s*/).map(&:strip).reject(&:empty?).each do |name|
      escaped = name.split.map { |word| Regexp.escape(word) }.join('\s+')
      reference = /(?<![[:alnum:]])(?:in the style of\s+|подражание\s+(?:sound of\s+)?|sound of\s+|inspired by\s+|like\s+)?#{escaped}(?![[:alnum:]])(?:['’]s|[-–— ](?:style|inspired)\b)?/i
      cleaned = cleaned.gsub(reference, '')
    end
    return text.to_s if cleaned == text.to_s

    cleaned.gsub(/\A[\s,]+|[\s,]+\z/, '').gsub(/,\s*(?=,)/, '').gsub(/, {2,}/, ', ')
  end

  def style(tags, requirements, instrumental:, limit:, gender: nil, artist: nil)
    literal = style_text(requirements, artist).strip
    tags = style_text(tags, artist)
    prefix = required_style(literal, instrumental: instrumental)
    raise 'Musical requirements exceed Suno style length limit' if prefix.length > limit

    locked = DIMENSIONS.select { |pattern| prefix.match?(pattern) }
    # A gender constraint still allows compatible register, delivery and mix details.
    if instrumental || (!gender && prefix.match?(ENSEMBLE))
      locked << VOCALS
    elsif gender || prefix.match?(VOCALS)
      locked << ENSEMBLE << /\binstrumental\b/i
      locked << MALE if gender == 'f' || (!gender && prefix.match?(FEMALE))
      locked << FEMALE if gender == 'm' || (!gender && prefix.match?(MALE))
      ranges = MALE_RANGES + FEMALE_RANGES
      requested = ranges.select { |range| prefix.match?(range) }
      locked.concat(ranges - requested) if requested.any?
    end
    seen = prefix.downcase.split(/,\s*/).map(&:strip)
    parts = prefix.empty? ? [] : [prefix]
    tags.split(/,(?![^()]*\))/).each do |raw|
      tag = raw.strip
      next if tag.empty? || seen.include?(tag.downcase)
      next if locked.any? { |pattern| tag.match?(pattern) }
      next if literal.include?('|') && (tag.include?('|') || tag.match?(/chord per bar/i))
      next if tag.match?(/\A(?:without|no)\s/i) && !prefix.empty?
      next if parts.sum(&:length) + parts.length * 2 + tag.length > limit

      parts << tag
      seen << tag.downcase
    end
    return gender == 'm' ? 'male vocals' : 'female vocals' if gender && parts.empty?
    raise 'Song composer returned unusable style' if parts.empty?
    parts.join(', ')
  end
end
