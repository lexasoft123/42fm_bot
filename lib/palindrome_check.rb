# Literal word checks for explicit requests and proposed reversal pairs in a reply.
module PalindromeCheck
  SUBJECT = /палиндром(?:а|ом|ы|ов|ами|ах|у|е)?/i
  QUOTED = /(?:«([^«»\n]+)»|"([^"\n]+)"|“([^“”\n]+)”)/

  def self.answer(text, reply: nil)
    request = text.to_s.strip
    return if request.empty? || request.length > 200

    if (m = /\A#{QUOTED}\s*(?:[—–-]\s*)?(?:это\s+)?палиндром\s*\?\z/i.match(request)) ||
       (m = /\A(?:проверь[, ]+)?(?:палиндром\s+ли|это\s+палиндром)\s*[:—-]?\s*#{QUOTED}\s*[?!.]?\z/i.match(request))
      return verdict(m.captures.compact.first)
    end
    return unless reply && reply['role'] == 'bot' && reply['msg'].to_s.match?(/\b#{SUBJECT}\b/i)

    if request.match?(/\A(?:а\s+)?(?:это\s+палиндром|палиндром\s+ли\s+это)\s*\?\z/i) && !reply['quote'].to_s.empty?
      return verdict(reply['quote'])
    end
    # A proposed A — B pair is ambiguous in ordinary conversation.
    # Require a prior palindrome discussion and a complete word shared with it.
    pair = /\A([[:alpha:]]{2,32})\s+[—–-]\s+([[:alpha:]]{2,32})[.!?]?\z/u.match(request)
    return unless pair
    a,b = pair.captures.map { |w| w.unicode_normalize.downcase }
    prior = reply['msg'].unicode_normalize.downcase.scan(/[[:alpha:]]+/)
    return unless prior.include?(a) || prior.include?(b)
    backwards = a.scan(/\X/).reverse.join
    backwards == b ? "Да, «#{a}» наоборот — «#{b}»." : "Если читать «#{a}» справа налево, получится «#{backwards}». С «#{b}» не совпадает."
  end

  def self.verdict(source)
    return if source.to_s.length > 140
    units = source.to_s.unicode_normalize.downcase.scan(/\X/).select { |g| g.match?(/\A[[:alnum:]]/) }
    return if units.empty?
    reverse = units.reverse
    units == reverse ? 'Да, это палиндром, если убрать пробелы, знаки препинания и не учитывать регистр.' :
      "Нет. Без пробелов и знаков препинания получается «#{units.join}», а в обратном порядке — «#{reverse.join}»."
  end
end
