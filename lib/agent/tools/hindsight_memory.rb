require_relative '../../hindsight_memory'

{
  'recall' => 'Найди сведения о прошлых событиях или предпочтениях участников, когда контекста недостаточно. Поиск по фактам чата, ответ придёт отдельным сообщением. Не используй для публичного поиска.',
  'reflect' => 'Сопоставь несколько фактов памяти чата для ответа о причинах, изменениях или повторяющихся событиях. Для простой справки используй recall. Ответ придёт отдельно.'
}.each do |mode, description|
  Agent::ToolRegistry.register(name: "hindsight_#{mode}", effect: :paid, description: description,
    handler: ->(_args, ctx) { HindsightMemory.enqueue(mode, ctx) })
end
