require_relative '../agent/tool_registry'
require_relative '../agent/tool_result'
require_relative 'memory'
require_relative 'skills'

module AgentV2
  class Tools
    READS = %w[calculate load_messages task_status radio_current_track radio_queue radio_search
               radio_listeners radio_history radio_meta].freeze
    Entry = Data.define(:description, :parameters, :handler)

    attr_reader :memory, :receipts

    def initialize(scope, radio:)
      @scope = scope
      @memory = Memory.new(scope.chat_id)
      @receipts = []
      @entries = {}
      context = { chat_id: scope.chat_id, forum_thread_id: scope.topic, forum_chat: scope.forum, radio: radio }.freeze
      READS.each do |name|
        next if name.start_with?('radio_') && !radio
        tool = Agent::ToolRegistry.find(name)
        next unless tool && tool.effect == :read && !tool.admin_only

        @entries[name] = Entry.new(tool.description, tool.parameters, ->(args) { tool.handler.call(args, context) })
      end
      @entries['load_skill'] = Entry.new(
        'Загрузи подходящую инструкцию перед выполнением. ' + Skills::CATALOG.map { |id, s| "#{id}: #{s[:description]}" }.join(' '),
        { 'id' => { type: 'string', enum: Skills::CATALOG.keys } },
        ->(args) { Skills::CATALOG.fetch(args.fetch('id')).fetch(:body) }
      )
      return if scope.forum || scope.topic || !HindsightMemory.fact_search?(scope.chat_id)

      @entries['knowledge_search'] = Entry.new(
        'Найди факты текущего чата. Можно один раз уточнить запрос. При сбое не делай вывод об отсутствии фактов.',
        { 'query' => { type: 'string' } },
        ->(args) { @memory.search(args.fetch('query')) }
      )
    end

    def definitions(conversation)
      @entries.map do |name, entry|
        properties = entry.parameters.transform_values { |spec| spec.except(:optional) }
        required = entry.parameters.reject { |_, spec| spec[:optional] }.keys
        schema = { type: 'object', properties: properties, required: required, additionalProperties: false }
        conversation.definition(name, entry.description, schema)
      end
    end

    def execute(call, request)
      entry = @entries[call.name]
      return { status: 'denied' } unless entry
      return { status: 'invalid_arguments' } unless valid?(call.args, entry.parameters)
      if call.name == 'task_status'
        ids = request.scan(/(?:#|задач[а-яё]*\s+|task\s+)(\d+)/i).flatten.map(&:to_i)
        id = call.args['task_id']
        valid_target = id ? ids.include?(id) : ids.empty?
        return { status: 'invalid_target' } unless valid_target
      end

      value = entry.handler.call(call.args)
      if call.name == 'task_status'
        @receipts << value.display_text
        return { status: 'displayed_separately' }
      end
      return value if call.name == 'knowledge_search'
      return { status: 'unavailable' } if value.nil?

      { status: 'ok', result: value.to_s[0, 8000] }
    rescue StandardError => e
      LOGGER.warn "[chat=#{@scope.chat_id}] agent_v2 tool=#{call.name} error=#{e.class}"
      { status: 'unavailable' }
    end

    private

    def valid?(args, parameters)
      return false unless (args.keys - parameters.keys).empty?

      parameters.all? do |key, spec|
        next spec[:optional] unless args.key?(key)

        value = args[key]
        next false if spec[:enum] && !spec[:enum].include?(value)
        case spec.fetch(:type)
        when 'integer' then value.is_a?(Integer) && value.between?(1, 2**63 - 1)
        when 'string' then value.is_a?(String) && value.size <= 1200 && !value.strip.empty?
        when 'boolean' then value == true || value == false
        when 'array'
          spec.dig(:items, :type) == 'number' && value.is_a?(Array) && value.size.between?(2, 16) &&
            value.all? { |n| n.is_a?(Numeric) && n.finite? && n.abs <= 1e100 }
        else false
        end
      end
    end
  end
end
