module AgentV2
  # Capabilities come from the exact per-round schemas sent to the model.
  class Tools
    def self.tool_name(definition)
      definition[:name] || definition.dig(:function, :name)
    end

    def initialize(definitions)
      @schemas = definitions.to_h do |definition|
        [Tools.tool_name(definition), definition[:input_schema] || definition.dig(:function, :parameters)]
      end
    end

    def offered?(name)
      @schemas.key?(name)
    end

    def reject_reason(name, args)
      schema = @schemas[name]
      return 'denied' unless schema
      return 'invalid_arguments' unless valid?(args, schema)
    end

    def invalid_fields(name, args)
      schema = @schemas.fetch(name)
      fields = schema.fetch(:properties)
      missing = Array(schema[:required]) - args.keys
      invalid = args.keys.reject { |key| fields.key?(key) && valid?(args[key], fields[key]) }
      (missing + invalid).first(12).map { |key| key.to_s.first(80) }
    end

    private

    def valid?(value, spec)
      return false if spec[:enum] && !spec[:enum].include?(value)
      case spec[:type]
      when 'object'
        fields = spec.fetch(:properties)
        value.is_a?(Hash) && (Array(spec[:required]) - value.keys).empty? &&
          value.all? { |key, entry| fields.key?(key) && valid?(entry, fields[key]) }
      when 'integer', 'number'
        kind = spec[:type] == 'integer' ? Integer : Numeric
        value.is_a?(kind) && value.finite? && value.between?(spec.fetch(:minimum, -1e100), spec.fetch(:maximum, 1e100))
      when 'string'
        value.is_a?(String) && value.length.between?(spec.fetch(:minLength, 0), spec.fetch(:maxLength, 64_000))
      when 'boolean'
        value == true || value == false
      when 'array'
        value.is_a?(Array) && value.size.between?(spec.fetch(:minItems, 0), spec.fetch(:maxItems, 256)) &&
          value.all? { |entry| valid?(entry, spec.fetch(:items)) }
      else false
      end
    end
  end
end
