require 'json'
require_relative 'read_dependencies'

module Agent
  # Optional context from the original tool call. Never sent to a tool handler.
  # Resolve quoted outputs against the actual request, not generated prompts.
  module ToolRouting
    INVALID = 'Проверь исходное сообщение, зависимость от источников и выбранный вариант запроса.'.freeze
    COMMON = {
      'prerequisite' => { type: 'string', enum: %w[none web read mixed],
        description: 'Если результат зависит от сведений из интернета (web), чата или библиотеки (read), обоих (mixed). Для независимого действия пропусти.' },
      'lookup_condition' => { type: 'string', description: 'Дословное условие из запроса, если действие зависит от результата проверки.' }
    }.freeze
    MEDIA = {
      'source' => { type: 'integer', description: 'ID принятого задания в цепочке ответов. Для нового запроса и просто вложенного файла пропусти.' },
      'deliverables' => { type: 'array', items: { type: 'string' }, minItems: 2, maxItems: 8,
        description: 'Для нескольких вариантов перечисли уникальные непересекающиеся фразы из задания для каждого варианта. Список одинаков во всех вызовах.' },
      'deliverable' => { type: 'string', description: 'Фраза из deliverables для этого вызова.' },
      'also_reply' => { type: 'boolean', description: 'Пользователь просит также отдельный текстовый ответ.' }
    }.freeze
    SEARCH = {
      'public_query' => { type: 'string', description: 'При поиске вместе с памятью обязательно скопируй сюда одну непрерывную цитату из вопроса с публичным названием. Сохрани падеж и порядок слов, ничего не добавляй. Из «где проходит выставка Тихий сад по афише?» скопируй «выставка Тихий сад».' },
      'single_public_statistic' => { type: 'boolean', description: 'Ищешь один числовой показатель по одному предмету и периоду.' },
      'image_show_results' => { type: 'boolean', description: 'Пользователь хочет и увидеть найденные фото, и использовать их для рисунка.' }
    }.freeze
    OUTPUT = COMMON.merge(MEDIA).freeze
    Route = Struct.new(:source, :deliverables, :deliverable, :prerequisite, :lookup_condition,
                       :also_reply, :public_query, :single_public_statistic, :image_show_results, keyword_init: true)

    module_function

    def fields_for(tool)
      return SEARCH if tool.name == 'google_search'
      return OUTPUT if tool.evidence_arguments || tool.uses_audio
      return COMMON if %i[write paid action].include?(tool.effect)
    end

    def schema(tool)
      properties = fields_for(tool)
      return unless properties

      { type: 'object', description: 'Укажи только применимые поля.', properties: properties, additionalProperties: false }
    end

    def parse(ctx, text, fields, tool: nil, public_search: false)
      return unless fields.is_a?(Hash)
      return if tool && fields.any? && (fields.keys - fields_for(tool).to_h.keys).any?

      route = Route.new(also_reply: fields['also_reply'] == true,
                        single_public_statistic: !public_search && fields['single_public_statistic'] == true,
                        image_show_results: fields['image_show_results'] == true)
      if public_search
        query = fields['public_query']
        return unless query.is_a?(String) && query.strip.length.between?(2, 600) && text.include?(query)
        route.public_query = query
      end
      if fields['source']
        route.source = linked_source(ctx, fields['source'], tool&.uses_audio)
        return unless route.source
      end
      if fields['deliverables'] || fields['deliverable']
        quotes = fields['deliverables']
        return unless quotes.is_a?(Array) && quotes.size.between?(2, 8)
        route.deliverables = quotes.map { |quote| output_location(text, route.source, quote) }
        route.deliverable = output_location(text, route.source, fields['deliverable'])
        return unless route.deliverables.all? && route.deliverables.include?(route.deliverable)
        return if route.deliverables.combination(2).any? { |(a, x), (b, y)| a == b && x.overlap?(y) }
      end
      kind = fields.fetch('prerequisite', 'none')
      return unless kind == 'none' || ReadDependencies::KINDS.key?(kind)
      route.prerequisite = kind
      if (condition = fields['lookup_condition'])
        return unless kind != 'none' && output_location(text, route.source, condition)
        route.lookup_condition = condition
      end
      route
    end

    def linked_source(ctx, id, uses_audio)
      return unless id.is_a?(Integer)
      rows = linked_replies(ctx)
      source = rows.find { |r| r['id'] == id }
      return if !source || source['fwd'] || source['quote'].present? || source['msg'].blank?
      if source['role'] == 'bot'
        owner = rows.find { |r| r['id'] == source['reply_to'] && r['role'] == 'user' }
        return unless owner && owner.dig('who', 'uid') == ctx[:user]&.uid
      end
      audio = ctx[:audio]
      return if uses_audio && audio && audio[:source] == :lookback && rows.none? { |r| r['id'] == audio[:message_id] }
      source
    end

    def output_location(text, source, quote)
      span = instruction_span(text, quote)
      return [nil, span] if span
      return unless source && (span = instruction_span(source.fetch('msg', '').to_s, quote))

      [source.fetch('id'), span]
    end

    def instruction_span(instruction, quote)
      return unless quote.is_a?(String) && quote.strip.length >= 4

      start = instruction.index(quote)
      return unless start && !instruction.index(quote, start + 1)

      start...(start + quote.length)
    end

    def linked_replies(ctx)
      id = ctx[:reply_to_message_id]
      return [] unless id.is_a?(Integer)
      history = ctx[:image_prompt_context]
      history = JSON.parse(history) if history.is_a?(String)
      topic = ctx[:forum_thread_id]
      scoped = ctx[:forum_chat] || !topic.nil?
      chain = []
      3.times do
        row = Array(history).find { |r| r.is_a?(Hash) && r['id'] == id && (!scoped || r['thread'] == topic) }
        unless row
          scope = Message.where(chat_id: ctx[:chat_id], message_id: id)
          scope = scope.where(message_thread_id: topic) if scoped
          m = scope.first
          break unless m
          row = { 'id' => id, 'role' => m.role, 'who' => { 'uid' => m.user_uid }, 'msg' => m.body,
                  'reply_to' => m.reply_to_message_id, 'fwd' => m.forwarded, 'photo' => m.attachment_photo_file_id.present? }
        end
        chain << row.slice('id', 'role', 'who', 'msg', 'reply_to', 'quote', 'fwd', 'photo')
        parent = row['reply_to']
        break unless parent.is_a?(Integer) && parent < id
        id = parent
      end
      chain
    end
  end
end
