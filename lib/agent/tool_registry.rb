require_relative 'tool_routing'

module Agent
  class ToolRegistry
    ToolDef = Struct.new(:name, :description, :parameters, :handler, :admin_only, :effect, :uses_audio, :resolve_target, :parallel_key, :evidence_arguments, keyword_init: true)

    class << self
      def tools
        @tools ||= []
      end

      def register(name:, description:, parameters: {}, handler:, admin_only: false, effect: :action, uses_audio: false, resolve_target: nil, parallel_key: nil, evidence_arguments: nil)
        if parallel_key && (!%i[read external_read].include?(effect) || resolve_target || uses_audio)
          raise ArgumentError, 'parallel tools must be independent reads'
        end
        tools << ToolDef.new(
          name: name, description: description,
          parameters: parameters, handler: handler,
          admin_only: admin_only, effect: effect, uses_audio: uses_audio, resolve_target: resolve_target,
          parallel_key: parallel_key, evidence_arguments: evidence_arguments
        )
      end

      def available_for(user_role:, exclude_names: [])
        excluded = Array(exclude_names).map(&:to_s)
        tools.reject { |t| (t.admin_only && user_role != 'admin') || excluded.include?(t.name) }
      end

      def definitions_for(user_role:, api_type:, exclude_names: [])
        available_for(user_role: user_role, exclude_names: exclude_names).map do |tool|
          definition_for(tool, api_type: api_type)
        end
      end

      def definition_for(t, api_type:)
        props    = build_properties(t.parameters)
        routing = ToolRouting.schema(t)
        props['routing'] = routing if routing
        required = t.parameters.reject { |_k, v| v.is_a?(Hash) && v[:optional] }.keys
        if api_type == 'anthropic'
          { name: t.name, description: t.description,
            input_schema: { type: 'object', properties: props, required: required } }
        else
          { type: 'function',
            function: { name: t.name, description: t.description,
                        parameters: { type: 'object', properties: props, required: required } } }
        end
      end

      def find(name)
        tools.find { |t| t.name == name }
      end

      private

      # Materialize a tool's parameter specs into JSON-schema properties:
      # strip internal-only keys (optional, enum_source, desc_suffix_source) and
      # resolve dynamic enum/description lambdas NOW — definitions_for runs
      # per-turn at runtime, after Settings is loaded, so lambdas that read
      # config (e.g. the generate_image `model` enum from ImageGen::Catalog)
      # are safe here even though they aren't at tool-require time.
      INTERNAL_PARAM_KEYS = %i[optional enum_source desc_suffix_source].freeze

      def build_properties(parameters)
        parameters.each_with_object({}) do |(name, spec), out|
          unless spec.is_a?(Hash)
            out[name] = spec
            next
          end
          p = spec.reject { |k, _| INTERNAL_PARAM_KEYS.include?(k) }
          if (es = spec[:enum_source])
            vals = es.call
            p = p.merge(enum: vals) unless vals.nil? || vals.empty?
          end
          if (ds = spec[:desc_suffix_source])
            suffix = ds.call
            p[:description] = "#{p[:description]}#{suffix}" if suffix && !suffix.empty?
          end
          out[name] = p
        end
      end
    end
  end
end
