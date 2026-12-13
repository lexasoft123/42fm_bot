Agent::ToolRegistry.register(
  name: 'weather', effect: :external_read,
  parallel_key: ->(args) { args['city'].strip.downcase if args['city'].is_a?(String) && !args['city'].strip.empty? },
  description: 'Показывает текущую погоду в указанном городе',
  parameters: { 'city' => { type: 'string', description: 'Название города' } },
  handler: ->(args, ctx) { Weather.new(args['city']).search!(raise_errors: true) }
)
