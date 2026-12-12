require_relative 'palindrome_check'

# Validate a model's proposed examples without substituting unrelated stock phrases.
module PalindromeList
  REQUEST = /(?:\b(?:придумай|дай|давай|накидай|накинь|подкинь|набросай|сочини|составь|предложи|напиши|выдай|сгенерируй|приведи|скинь|хочу|ещ[её])\b[^.!?:;\n]{0,50}\bпалиндром(?:ы|ов)\b|\b(?:\d+|десять|пять|три|два)\s+палиндром(?:а|ов)\b)/i
  NUMBER = /(?:\b(\d{1,2})|\b(два|три|пять|десять))\s+палиндром(?:а|ов)\b/i
  ITEM = /\A\s*(?:\d{1,3}[.)]|[-*•])\s+(.+?)\s*\z/
  EXTRA = /\b(?:переведи|объясни|поясни|разбери|оцени|проверь|нарисуй|спой|песню|ответь|сравни|найди|погугли|поищи|обсуждали|вспомни|цитируй|сколько|какие|почему|объяснение|перевод|неверные|неправильные|неудачные)\b/i

  HINT = 'Составь нумерованный список осмысленных палиндромов на запрошенную тему. Пиши только сами примеры, по одному на строку, без пояснений. Каждый пример должен читаться по буквам одинаково в обе стороны после удаления пробелов и пунктуации. Не повторяй примеры пользователя. Если задано число, дай несколько запасных вариантов для проверки. Не добавляй бессмысленную зеркальную половину.'

  def self.enabled?
    Settings.respond_to?(:knowledge) &&
      (Settings.knowledge || {})['validate_palindrome_lists'] == true
  end

  def self.request?(text)
    first, *rest = text.to_s.strip.lines.map(&:strip)
    return false unless first && first.size <= 240 && !first.match?(EXTRA)
    return false if first.match?(/\b(?:не\s+(?:придум|дай|сочи)|из\s+(?:чата|истории|памяти)|не\s*палиндром)/i)
    # Multiline examples provide useful evidence of intent. Never interpret a
    # second instruction or an explanation below the first line as an example.
    rest = rest.reject(&:empty?)
    return false unless rest.all? { |s| mirror_key(s) }
    first.match?(REQUEST) || (first.match?(/\bпалиндром(?:ы|ов)\b/i) && rest.size >= 2)
  end

  def self.mirror_key(text)
    return unless text.size.between?(2,180)
    units = text.unicode_normalize.downcase.scan(/\X/).select { |g| g.match?(/\A[[:alnum:]]/) }
    units.join if units.size >= 2 && units == units.reverse
  end

  def self.candidate(line)
    value = line.delete('*_`').strip
    variants = [value]
    variants << Regexp.last_match(1) if value =~ /\A[«“"]([^»”"]+)[»”"]\s+(?:[—–-]|\().+\z/
    variants << value.split(/\s+[—–-]\s+|\s+\(/,2).first
    variants.uniq.each do |s|
      s = s.sub(/\A«(.*)»[.!]?\z/, '\\1').sub(/\A"(.*)"[.!]?\z/,'\\1').strip
      key = mirror_key(s)
      return [key,s] if key
    end
    nil
  end

  def self.validate(request, draft)
    return draft unless request?(request)
    raw = draft.to_s.lines.filter_map { |s| ITEM.match(s.chomp)&.[](1) }
    return draft if raw.empty? # Plain refusals, service errors and questions are not lists.
    match = NUMBER.match(request.lines.first)
    count = match && (match[1]&.to_i || {'два'=>2,'три'=>3,'пять'=>5,'десять'=>10}[match[2].downcase])
    supplied = request.lines.drop(1).filter_map { |l| mirror_key(l.strip) }
    items = raw.filter_map { |line| candidate(line) }.uniq(&:first).reject { |key,_| supplied.include?(key) }
    items = items.first(count) if count
    return 'Не смог подобрать ни одного подходящего палиндрома.' if items.empty?
    prefix = if count && items.size < count
      "Подходящих примеров — #{items.size} из #{count}.\n"
    else
      ''
    end
    prefix + items.each_with_index.map { |(_,s),i| "#{i+1}. #{s}" }.join("\n")
  end
end
