require_relative '../../hindsight_memory'

{
  'recall' => 'Найди сведения о прошлых событиях или предпочтениях участников, когда контекста недостаточно. Поиск по фактам чата, ответ придёт отдельным сообщением. Не используй для публичного поиска.',
  'reflect' => 'Сопоставь несколько фактов памяти чата для ответа о причинах, изменениях или повторяющихся событиях. Для простой справки используй recall. Ответ придёт отдельно.'
}.each do |mode, description|
  parameters = mode == 'recall' ? {
    'reply_author_question' => { type: 'string', optional: true,
      description: 'Если спрашивают об авторе сообщения в reply, сформулируй краткий нейтральный вопрос об этом авторе, сохрани все запрошенные детали. Если спрашивают о тексте или о названном в нём человеке, используй use_reply_context.' },
    'use_reply_context' => { type: 'boolean', optional: true,
      description: 'Укажи true, если без сообщения, на которое отвечает пользователь, непонятно, о ком или о чём вопрос. Для самостоятельного вопроса оставь false.' }
  } : {}
  Agent::ToolRegistry.register(name: "hindsight_#{mode}", effect: :paid, description: description, parameters: parameters,
    handler: ->(args, ctx) { HindsightMemory.enqueue(mode, ctx, reply_author_question: args['reply_author_question']) })
end
