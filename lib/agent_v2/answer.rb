module AgentV2
  module Answer
    FAILURE = 'Не удалось получить надёжный ответ. Попробуй уточнить запрос.'.freeze
    STALE = 'Сведения в памяти изменились. Спроси ещё раз.'.freeze
    INTERNAL = %r{</?(?:tool_call|think|analysis)\b|\[deferred\b|internal[_ ]monologue|assistant\s+to=|
      "(?:tool_calls?|tool_use|arguments|input_schema|action_status|task_id)"\s*:|
      "name"\s*:\s*"[^"]+"[^{}]{0,80}"input"\s*:|tg://user|жпт\s+не\s+жпт|\(skip\)}ix
    SUBJECT = /(?:картинк|задач|изображени|видео|трек|генераци)[а-яё]*|\b(?:image|task|track|video)\b/i
    STATE = /готов[оа]?|доставлен|заверш[её]н|отмен[её]н|выполняется|в\s+очеред[ьи]|отправлен|запущен|
             \b(?:queued|ready|delivered|cancelled|canceled|submitted|completed|processing)\b/ix
    ACTION = /(?:поставил|отправил|отменил|создал|запустил)[аи]?\s+(?:в\s+очередь|#{SUBJECT})/i

    module_function

    # Only the native renderer can contribute lifecycle receipts. The prose
    # filter is defense in depth and never grants execution rights.
    def render(text, tools)
      sections = tools.receipts.uniq
      if !tools.memory.current?
        sections << STALE
      elsif safe_prose?(text.to_s)
        sections << text.strip
      end
      sections.empty? ? FAILURE : sections.join("\n\n")
    end

    def safe_prose?(text)
      return false if text.strip.empty? || text.match?(INTERNAL) || text.match?(ACTION)
      return false if text.match?(/#{SUBJECT}.{0,45}#{STATE}|#{STATE}.{0,30}#{SUBJECT}/i)

      names = Agent::ToolRegistry.tools.map(&:name) + %w[load_skill knowledge_search]
      !text.match?(/\b(?:#{Regexp.union(names)})\s*\(/i)
    end
  end
end
