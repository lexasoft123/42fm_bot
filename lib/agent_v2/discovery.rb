module AgentV2
  # The catalog is turn-local. Only a selected name can resolve dynamic properties.
  class Discovery
    NAME = 'load_tools'.freeze
    MAX_ROUNDS = 3
    HELP = 'Выбери нужные инструменты по имени одним отдельным вызовом. Их полные параметры появятся в следующем ходе. Это не запускает действие. Если инструменты не нужны, ответь сразу.'.freeze
    attr_reader :rounds, :selected

    def initialize(conversation, names, selected, &resolve)
      @conversation = conversation
      @resolve = resolve
      @names = names
      @selected = selected & names
      @definitions = {}
      @rounds = 0
    end

    def pending?(name)
      @rounds < MAX_ROUNDS && @names.include?(name) && !@selected.include?(name)
    end

    def definition(name)
      return unless @names.include?(name)

      @definitions[name] ||= @resolve.call(name)
    end

    def definitions
      result = @selected.map { |name| definition(name) }
      pending = @names - @selected
      return result if pending.empty? || @rounds >= MAX_ROUNDS

      items = { type: 'string', enum: pending }
      schema = { type: 'object', additionalProperties: false, required: ['names'],
                 properties: { 'names' => { type: 'array', minItems: 1, maxItems: pending.size, items: items } } }
      hint = pending.include?('knowledge_search') ? ' Для внутренних шуток и отсылок к прошлому чата проверь knowledge_search.' : ''
      result << @conversation.definition(NAME, HELP + hint, schema)
    end

    def select(calls, catalog)
      @rounds += 1
      return { status: 'separate_call_required' } unless calls.all? { |call| call[:name] == NAME }
      calls.each do |call|
        error = catalog.reject_reason(NAME, call[:input])
        return { status: error } if error
      end
      names = calls.flat_map { |call| call[:input].fetch('names') }.uniq
      @selected |= names
      { status: 'loaded', names: names }
    end
  end
end
