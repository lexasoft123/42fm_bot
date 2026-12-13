require 'bigdecimal'

Agent::ToolRegistry.register(
  name: 'calculate', effect: :read,
  description: 'Точная арифметика без сети. Сначала приведи исходные числа к сопоставимым единицам и базе сравнения. Для последовательного деления передай числитель и делители по порядку.',
  parameters: {
    'operation' => { type: 'string', enum: %w[add subtract multiply divide],
                     description: 'Операция, выполняемая слева направо' },
    'operands' => { type: 'array', items: { type: 'number' }, description: 'От 2 до 16 чисел' }
  },
  handler: ->(args, _ctx) {
    operation = args['operation']
    operands = args['operands']
    unless %w[add subtract multiply divide].include?(operation) &&
           operands.is_a?(Array) && operands.length.between?(2, 16) &&
           operands.all? { |number| number.is_a?(Numeric) && number.finite? && number.abs <= 1e100 }
      next 'Ошибка вычисления: укажи одну поддерживаемую операцию и от 2 до 16 конечных чисел.'
    end
    if operation == 'divide' && operands.drop(1).any?(&:zero?)
      next 'Ошибка вычисления: деление на ноль.'
    end

    first, *rest = operands.map { |number| BigDecimal(number.to_s) }
    result = rest.reduce(first) do |value, operand|
      case operation
      when 'add' then value + operand
      when 'subtract' then value - operand
      when 'multiply' then value * operand
      when 'divide' then value.div(operand, 24)
      end
    end
    result.to_s('F')
  }
)
