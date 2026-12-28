require 'date'
require 'set'

# Scoped, read-only archive queries. These calculations do not send history
# to a model or include message bodies in diagnostic logs.
module ChatHistoryWindow
  module_function

  LIMIT = 300
  MOSCOW = '+03:00'.freeze
  WINDOW = /(?:(?:последн[[:alpha:]]*|нафлудил[аи]?\s+на)\s+(\d{1,5})\+?|(\d{1,5})\+?\s+последн[[:alpha:]]*)\s+(?:сообщен|реплик)/i
  RECAP = /(?:суммар|саммари|резюм|сводк|кратк|перескаж|пересказ|обсужда|суммир|итог|о ч[её]м|что происходило|нафлудил|написали)/i
  COUNT = /(?:сколько|количеств|посчита|подсчита)/i
  SWEARING = /(?:ругательств|ругались|матер[нш]|матюк|нецензур|ненорматив|сквернослов|бран[ьи]|\bмат(?:а|ов|ы|ом)?\b)/i
  # Explicit lexical rule. Do not equate every insult with an obscene word.
  OBSCENE = /\A(?:(?:на|по|за|вы|про|от|до|раз|у|пере|при|под|съ|объ|с)?(?:ху(?:й|я|ю|ем|ев|ёв|йн|ил|яр|яч)|пизд|[её]б(?:а|у|и|ё|е|л|н|ок))|бля(?:д|т|ха-муха|\z))/i
  STOP = %w[этот этого этом эти этой этих это так тут там вот они она оно был была были как что чтобы если для про при или ещё уже всех весь есть нет меня тебе тебя него него мне нам нас вас без когда тогда может можно просто тоже только даже очень надо здесь после перед через потом какой какая какие чего себе ещё больше меньше который которые которую который бот тебе ответ сообщение сообщения картинка фото].to_set.freeze

  def intent(text, history_reply:)
    s = text.to_s
    return if s.match?(/не (?:пересказывай|считай|подсчитывай|суммируй|анализируй)|не надо (?:считать|пересказывать)/i)
    if (m = s.match(WINDOW))
      n = (m[1] || m[2]).to_i
      if s.match?(COUNT) && s.match?(SWEARING)
        return [:profanity, n]
      end
      if s.match?(COUNT) && (q = s.match(/(?:слов[ао]?|фраз[ауые]|упоминани[йяе]|встречается)\s*[«“"]([^»”"\n]{1,80})[»”"]/i))
        return [:literal, n, q[1]]
      end
      return [:recent, n] if s.match?(RECAP) && !s.match?(COUNT)
    elsif s.match?(/\bгод(?:а)?\s+назад\b/i) &&
          (s.match?(/(?:что (?:тут |здесь |в чате )?(?:было|происходило)|о ч[её]м (?:тут |здесь )?(?:говорили|спорили)|что обсуждали)/i) ||
            (history_reply && s.length <= 90 && s.match?(/\A(?:бот[, ]+)?(?:а |и |ну |ровно |примерно |что |было |там |тут |здесь |же )*год назад[?!. ]*\z/i)))
      return [:anniversary, LIMIT]
    end
    nil
  end

  def recap_parent?(text)
    text.to_s.match?(RECAP) || text.to_s.match?(/что (?:тут|там|здесь|в чате) (?:творится|происходит|случилось)/i)
  end

  def answer(text:, chat_id:, origin:, forum_chat:, thread_id:, reply_id:)
    return unless origin.is_a?(Integer) && origin.positive?
    return unless text.to_s.match?(WINDOW) || text.to_s.match?(/год назад/i)

    scope = Message.where(chat_id: chat_id)
    scope = scope.where(message_thread_id: thread_id) if forum_chat || thread_id
    parent = scope.find_by(role: 'bot', message_id: reply_id) if reply_id && text.to_s.match?(/год назад/i)
    parent_request = scope.find_by(role: 'user', message_id: parent.reply_to_message_id) if parent&.reply_to_message_id
    mode, n, literal = intent(text, history_reply: recap_parent?(parent_request&.body))
    return unless mode
    return "Можно проверить от 1 до #{LIMIT} сообщений за запрос." unless n.between?(1, LIMIT)
    anchor = scope.find_by(message_id: origin)
    return 'Не удалось определить границу запрошенной истории.' unless anchor
    # Stable when multiple rows share a timestamp. Real-time insertions after
    # the request cannot leak into its window even if the answer is delayed.
    rows = scope.where('id < ?', anchor.id)
    ordering = { id: :desc }
    if mode == :anniversary
      day = anchor.created_at.getlocal(MOSCOW).to_date.prev_year
      start = Time.new(day.year, day.month, day.day, 0, 0, 0, MOSCOW)
      rows = rows.where(created_at: start...(start + 86_400))
      ordering = { created_at: :desc, id: :desc }
      total = rows.count
      return "За #{day.strftime('%d.%m.%Y')} по Москве в этой истории нет сохранённых сообщений." if total.zero?
    end
    records = rows.order(ordering).limit(n).pluck(:role, :body).reverse
    return 'До этого запроса в этой истории нет сохранённых сообщений.' if records.empty?
    header = if mode == :anniversary
      "#{day.strftime('%d.%m.%Y')} по Москве, сообщений: #{total}. " +
        (total > n ? "В обзоре последние #{n}." : 'В обзоре весь день.')
    else
      "Проверено #{records.length} из #{n} запрошенных сообщений."
    end
    case mode
    when :profanity, :literal
      pattern = if literal
        /(?<![[:alnum:]_])#{Regexp.escape(literal)}(?![[:alnum:]_])/i
      end
      hits = records.map do |_, body|
        pattern ? body.to_s.scan(pattern).size : body.to_s.scan(/[[:alpha:]]+/).count { |w| w.match?(OBSCENE) }
      end
      label = literal ? "Совпадений «#{literal}»" : 'Совпадений по словарю русского мата'
      note = literal ? 'Без учёта регистра, только целые слова.' : 'Считаются формы четырёх основных матерных корней. Другие оскорбления и маскировки не учтены.'
      "#{label} — #{hits.sum}, в сообщениях — #{hits.count(&:positive?)}. #{header} #{note}"
    else
      "#{header}\n#{extractive_recap(records)}"
    end
  end

  def extractive_recap(records)
    entries = records.each_with_index.filter_map do |(role, body), index|
      line = body.to_s.gsub(%r{https?://\S+}, ' ').gsub(/@[[:alnum:]_]+/, ' ').gsub(/\s+/, ' ').strip
      next if line.empty? || line.match?(/\A\[[^\]]+\]\z/)
      terms = line.downcase.scan(/[[:alpha:]]{4,}/).reject { |w| STOP.include?(w) }.uniq
      next if terms.empty?
      [index, role, line, terms]
    end
    return 'В окне нет содержательного сохранённого текста.' if entries.empty?
    counts = entries.flat_map(&:last).tally
    used = Set.new
    chosen = []
    [3, entries.size].min.times do
      best = (entries - chosen).max_by do |_, role, line, terms|
        weights = terms.map { |w| used.include?(w) ? 0 : Math.log(1 + counts.fetch(w)) }
        weights.max(6).sum / Math.sqrt([terms.size, 6].min) * (role == 'bot' ? 0.6 : 1.0)
      end
      break if best.nil? || (best.last - used.to_a).empty?
      chosen << best
      used.merge(best.last)
    end
    lines = chosen.sort_by(&:first).map do |_, _, line, _|
      snippet = line.size > 120 ? line[0,117].sub(/\s+\S*\z/, '') + '…' : line
      "• #{snippet}"
    end
    "Характерные реплики по порядку:\n#{lines.join("\n")}"
  end
end
