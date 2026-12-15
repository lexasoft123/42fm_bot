# The agent sometimes puts the requested voice only in the style description.
# Resolve it from the user's instructions before persisting the provider controls.
module SunoVoice
  module_function

  MULTIPLE = /\b(?:duets?|alternating\s+voices|дуэт[а-яё]*|смен[аыу]\s+голосов|
                   (?:fe)?male\s*(?:and|or|&|\/)\s*(?:fe)?male|
                   (?:муж|жен)ск[а-яё]+\s*(?:и|или|\/)\s*(?:муж|жен)ск[а-яё]+)\b/ix
  NEGATED = /\b(?:не|без|никакого|исключи|вместо|not|no|without|avoid|instead of|don't want)\s+(?:a |the )?\z/i
  SUBJECT = /\b(?:про|о|об|about)(?:\s+том?,?)?(?:\s+(?:как|how|a|the))?\s+\z/i
  SECTION = /(?:verses?|chorus(?:es)?|bridge|куплет[а-яё]*|припев[а-яё]*|бридж[а-яё]*)/i
  # Allow intervening timbre adjectives, as in "мужской хриплый голос".
  MODIFIERS = /(?:[ \t-]+(?!(?:и|или|а|не|без|and|or|not|with|without)\b)[[:alpha:]]+){0,3}[ \t-]+/i
  VOICE = /(?:голос(?:а|ом|у)?|вокал(?:а|ом|у)?|баритон[а-яё]*|тенор[а-яё]*|сопрано|меццо|voices?|vocals?|vocalists?|singers?|lead|singing)/i
  SING = /(?:по[её]т|пела?|спо[её]т|исполняет|sung by|performed by)/i
  CUES = {
    'm' => ['мужск[а-яё]+|male', 'мужчина|мужчины|парень|man|guy|male', 'вокалист(?:ом)?|певец|певцом'],
    'f' => ['женск[а-яё]+|female', 'женщина|женщины|девушка|девушки|woman|girl|female', 'вокалистк[аией]+|певиц[аей]+']
  }.transform_values do |adj, person, singer|
    /\b(?:
      (?:#{adj})#{MODIFIERS}#{VOICE} |
      (?:#{adj})\s+(?:in\s+(?:the\s+)?|в\s+)?#{SECTION} |
      #{SECTION}(?:\s*[:—-]\s*|\s+)(?:#{adj}) |
      #{VOICE}(?:\s*[:—-]\s*|\s+)(?:(?:должен\s+быть|must\s+be|should\s+be)\s+)?(?:#{adj}|#{person}) |
      (?:спой|пой|перепой)\s+(?:#{adj}) |
      #{SING}\s+(?:a\s+)?(?:#{person}) |
      (?:#{person})\s+(?:#{SING}|sings?) |
      (?:#{SING}|нужен|нужна|с)\s+(?:#{singer})
    )\b/ix
  end.freeze

  # Preserve mixed parts when the agent supplied a single value without a
  # matching request. A named instrument is not a second vocal part.
  def mixed_description?(text)
    voices = text.gsub(/\b(?:tenor|baritone|тенор|баритон)[ -](?:sax\w*|сакс[а-яё]*)\b/i, '')
    multiple?(voices) ||
      (voices.match?(/\b(?:male|baritone|tenor)\b|мужск|баритон|тенор/i) &&
       voices.match?(/\b(?:female|soprano|contralto)\b|женск|сопрано|контральто/i))
  end

  def multiple?(text)
    text.to_enum(:scan, MULTIPLE).any? { !NEGATED.match?(Regexp.last_match.pre_match) }
  end

  def resolve(args, ctx, request: ctx[:request_text], inherited: nil, instrumental: false)
    return if instrumental

    fallback = args['vocal_gender'].to_s.strip.presence || inherited
    instructions = ctx[:user_initiated] == false ? [] : [ctx[:original_request_text], request]
    excluded = []
    instructions.compact.uniq.each do |text|
      %w[lyrics chorus].each do |key|
        text = text.gsub(args[key], ' ') if args[key].is_a?(String) && !args[key].empty?
      end
      text = text.gsub(/«[^»]*»|"[^"]*"|“[^”]*”/, ' ')
      return if multiple?(text)

      selected = CUES.filter_map do |gender, pattern|
        next if excluded.include?(gender)

        requested = text.to_enum(:scan, pattern).any? do
          prefix = Regexp.last_match.pre_match
          next false if SUBJECT.match?(prefix)
          if NEGATED.match?(prefix)
            excluded << gender
            next false
          end
          true
        end
        gender if requested
      end
      return selected.one? ? selected.first : nil if selected.any?
    end
    description = args['music_requirements'] || args['style']
    fallback unless excluded.include?(fallback) || mixed_description?(description.to_s)
  end
end
