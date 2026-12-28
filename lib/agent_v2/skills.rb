module AgentV2
  module Skills
    # The release pins these exact versions. Model input never resolves a path.
    CATALOG = {
      'show-announcement-v1' => {
        description: 'Черновик анонса передачи по брифу или прошлому выпуску. Не для проверки текущего эфира.',
        body: 'Уточни, какой выпуск имеется в виду. Проверь ведущего, дату, местное время и станцию. ' \
              'Для прежнего формата обратись к истории. Явные правки автора относятся к этому черновику. ' \
              'Спроси о существенном противоречии. Верни короткий текст без заявления о публикации.'
      },
      'community-history-v1' => {
        description: 'Вопрос о прошлом событии или участнике этого чата. Не для общих справок.',
        body: 'Различай автора, цитируемого человека и предмет вопроса по UID и цепочке ответов. ' \
              'Проверь историю и при необходимости доступные факты. Различай дату объявления и дату события. ' \
              'Отделяй мнения от проверяемых утверждений. Если сведения расходятся или отсутствуют, скажи об этом.'
      }
    }.freeze

    module_function

    def definition(conversation)
      descriptions = CATALOG.map { |id, skill| "#{id}: #{skill[:description]}" }
      schema = { type: 'object', properties: { 'id' => { type: 'string', enum: CATALOG.keys } },
                 required: ['id'], additionalProperties: false }
      conversation.definition('load_skill', "Загрузи подходящую инструкцию перед выполнением. #{descriptions.join(' ')}", schema)
    end

    def load(input)
      { status: 'ok', result: CATALOG.fetch(input.fetch('id')).fetch(:body) }
    end
  end
end
