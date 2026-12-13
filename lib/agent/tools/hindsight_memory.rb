require_relative '../../hindsight_memory'

{
  'recall' => 'Найди сведения о прошлых событиях или предпочтениях участников, когда контекста недостаточно. Поиск по фактам чата. Независимую публичную часть можно проверить веб-поиском в том же ходе. Для одного вопроса выбери один объект и вызови Recall один раз. В ответе на чужую реплику запрос общей характеристики человека без имени обычно относится к собеседнику, даже если его реплика тоже содержит вопрос. Явное имя или ссылка на упомянутого в тексте человека имеют приоритет. Не используй для публичного поиска.',
  'reflect' => 'Сопоставь несколько фактов памяти чата для ответа о причинах, изменениях или повторяющихся событиях. Для простой справки используй recall. Ответ придёт отдельно.'
}.each do |mode, description|
  parameters = mode == 'recall' ? {
    'target' => { type: 'string', enum: %w[question_subject named_profile reply_content reply_author reply_author_profile],
      description: 'Кого или что искать? question_subject — предмет уже назван в вопросе, даже если пользователь отвечает другому человеку. named_profile — только общий портрет явно названного человека. Вопрос об одном событии, дате или высказывании относится к question_subject. reply_content — событие, текст или человек, упомянутый в предыдущей реплике. reply_author — конкретный вопрос о самом отправителе той реплики. reply_author_profile — общая справка или досье на самого отправителя.' },
    'reply_author_question' => { type: 'string', optional: true,
      description: 'Для вопросов об отправителе: нейтральная формулировка запроса об отправителе.' }
  } : {}
  Agent::ToolRegistry.register(name: "hindsight_#{mode}", effect: :paid, description: description, parameters: parameters,
    handler: ->(args, ctx) {
      target = args['target']
      if %w[reply_author reply_author_profile].include?(target)
        question = args['reply_author_question'].presence || ctx[:memory_question] || ctx[:original_request_text]
        HindsightMemory.enqueue(mode, ctx, reply_author_question: question, profile: target == 'reply_author_profile')
      elsif target == 'named_profile'
        HindsightMemory.enqueue(mode, ctx, named_profile: true)
      else
        HindsightMemory.enqueue(mode, ctx, profile_candidate: target == 'question_subject')
      end
    })
end
