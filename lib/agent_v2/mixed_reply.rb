module AgentV2
  # Only the action proposal can carry the content. The provider's later
  # acknowledgement is never a user-visible description of the job.
  module MixedReply
    FIELDS = {
      'job_request' => { type: 'string', description: 'Дословная цитата задания на действие или проверку статуса.' },
      'text_request' => { type: 'string', description: 'Другая дословная цитата, где автор просит самостоятельный текст.' },
      'text' => { type: 'string', minLength: 1, description: 'Только запрошенный текст без отчёта, обещания или статуса задачи.' }
    }.freeze

    module_function

    def offer(fields)
      routing = fields.fetch('routing', { type: 'object', additionalProperties: false, properties: {} })
      properties = routing.fetch(:properties).dup
      if properties.key?('source')
        properties['source'] = properties['source'].merge(description: 'Только ID предыдущей реплики в replies.')
        properties['deliverables'] = properties['deliverables'].merge(description: 'Цитаты для 2–8 заказов этого инструмента. Не включай текстовый ответ.')
        properties['deliverable'] = properties['deliverable'].merge(description: 'Текущая цитата из deliverables. Для одного заказа пропусти оба поля.')
      end
      fields['routing'] = routing.merge(properties: properties.merge(
        'also_reply' => { type: 'boolean', description: 'Есть отдельная текстовая часть. Передай её в text_reply.' },
        'text_reply' => { type: 'object', properties: FIELDS, required: FIELDS.keys, additionalProperties: false }
      ))
    end

    def extract(input, request, correction)
      return unless input && input['text'].present?

      job = locate(request, input.fetch('job_request'))
      text = locate(correction || request, input.fetch('text_request'))
      return unless job && text
      return if !correction && job.overlap?(text)

      [input.fetch('text'), correction ? nil : text]
    end

    def locate(request, quote)
      quote = quote.strip
      return if quote.empty?
      start = request.index(quote)
      start...(start + quote.length) if start && start == request.rindex(quote)
    end
  end
end
