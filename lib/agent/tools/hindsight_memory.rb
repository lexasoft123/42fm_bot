require_relative '../../hindsight_memory'

{
  'recall' => 'Найди сведения о прошлых событиях или предпочтениях участников, когда контекста недостаточно. Поиск по фактам чата, ответ придёт отдельным сообщением. Не используй для публичного поиска.',
  'reflect' => 'Сопоставь несколько фактов памяти чата для ответа о причинах, изменениях или повторяющихся событиях. Для простой справки используй recall. Ответ придёт отдельно.'
}.each do |mode, description|
  parameters = mode == 'recall' ? {
    'use_reply_context' => { type: 'boolean', optional: true,
      description: 'Укажи true, если без сообщения, на которое отвечает пользователь, непонятно, о ком или о чём вопрос. Для самостоятельного вопроса оставь false.' }
  } : {}
  Agent::ToolRegistry.register(name: "hindsight_#{mode}", effect: :paid, description: description, parameters: parameters,
    handler: ->(_args, ctx) { HindsightMemory.enqueue(mode, ctx) })
end
