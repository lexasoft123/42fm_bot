Agent::ToolRegistry.register(
  name: 'weather', effect: :external_read,
  description: 'Показывает текущую погоду в указанном городе',
  parameters: { 'city' => { type: 'string', description: 'Название города' } },
  handler: ->(args, ctx) { Weather.new(args['city']).search! }
)
