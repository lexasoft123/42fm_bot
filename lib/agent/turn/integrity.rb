module Agent
  class Turn
    private

    def integrity_violation?(text)
      value = text.to_s
      return true if value.strip.empty?
      return true if value.match?(/жпт\s+не\s+жпт/i)
      return true if value.match?(/(?:internal[\s_-]*monologue|внутренн(?:ий|ее)\s+(?:монолог|рассуждени\w*))\s*:?/i)
      return true if value.match?(/\.fullname\b/i)
      return true if value.match?(/\[deferred(?:\s|\]|,)/i)
      return true if value.match?(/<\/?(?:tool_call|think)(?:\s|>)/i)
      return true if value.match?(/\banalysis\s*:|assistant(?:\s+to|[-_]to)\s*[=:]/i)
      return true if value.match?(/\b(?:remember|forget)\s*\(/i)
      return true if tool_payload_json?(value)
      return true if operational_claim_unverified?(value)

      prose = value
      tool_names = Agent::ToolRegistry.tools.map(&:name).reject { |name| name.to_s.empty? }
      return false if tool_names.empty?

      prose.match?(/(?:\A|[\s`'"*:;,>\-])(?:#{tool_names.map { |name| Regexp.escape(name) }.join('|')})\s*\(/i)
    end

    def tool_payload_json?(text)
      json_candidates(text).any? do |candidate|
        parsed = JSON.parse(candidate)
        tool_payload_node?(parsed)
      rescue JSON::ParserError
        false
      end
    end

    def action_outcome_message(text)
      parsed = JSON.parse(text)
      return unless parsed.is_a?(Hash)
      return unless Agent::ToolResult::ACTION_STATUSES.include?(parsed['status'].to_s)
      return unless parsed['action'].is_a?(String)
      canonical = canonical_json(parsed)
      identities = @trusted_action_payloads[canonical]
      return unless identities && identities.all? { |identity| @latest_evidence[identity]&.dig(:canonical) == canonical }

      message = parsed['message'].to_s.strip
      return if message.empty? || integrity_violation?(message)
      message
    rescue JSON::ParserError
      nil
    end

    def deterministic_safe_output(text)
      stripped = text.to_s.sub(/\A\s*\[deferred[^\]]*\]\s*/i, '').strip
      return stripped unless stripped.empty? || integrity_violation?(stripped)

      if !task_status_request_args
        return 'Не могу уверенно определить это по изображению.' if image_content_question?
        return SAFE_FAILURE_REPLY
      end
      operational_claims(text).empty? ? SAFE_FAILURE_REPLY : UNKNOWN_STATUS_REPLY
    end

    def tool_payload_node?(node)
      case node
      when Array
        node.any? { |item| tool_payload_node?(item) }
      when Hash
        keys = node.keys.map(&:to_s)
        return true if (keys & %w[tool_call tool_calls function_call tool_use tool_use_id]).any?
        return true if keys.include?('function') && node['function'].is_a?(Hash)
        return true if %w[tool_use tool_call function_call].include?((node['type'] || node[:type]).to_s)
        return true if keys.include?('name') && (keys & %w[arguments input]).any?
        name = node['name'] || node[:name] || node['action'] || node[:action]
        return true if name && Agent::ToolRegistry.find(name.to_s)
        node.values.any? { |value| value.is_a?(Hash) || value.is_a?(Array) ? tool_payload_node?(value) : false }
      else
        false
      end
    end

    def json_candidates(text)
      candidates = [text.to_s.strip]
      text.to_s.scan(/```(?:json)?\s*(.*?)```/mi) { |match| candidates << match.first.strip }
      candidates.concat(balanced_json_fragments(text.to_s))
      candidates.reject(&:empty?).uniq
    end

    def balanced_json_fragments(text)
      fragments = []
      stack = []
      start = nil
      quote = false
      escaped = false
      text.each_char.with_index do |char, index|
        if quote
          if escaped
            escaped = false
          elsif char == '\\'
            escaped = true
          elsif char == '"'
            quote = false
          end
          next
        end
        if char == '"'
          quote = true unless stack.empty?
        elsif char == '{' || char == '['
          start = index if stack.empty?
          stack << char
        elsif char == '}' || char == ']'
          next if stack.empty?
          expected = char == '}' ? '{' : '['
          if stack.last == expected
            stack.pop
            if stack.empty? && start
              fragments << text[start..index]
              start = nil
            end
          else
            stack.clear
            start = nil
          end
        end
      end
      fragments
    end

    def canonical_json(value)
      normalized = case value
      when Hash
        value.keys.map(&:to_s).sort.each_with_object({}) do |key, out|
          original_key = value.key?(key) ? key : value.keys.find { |candidate| candidate.to_s == key }
          out[key] = JSON.parse(canonical_json(value[original_key]))
        end
      when Array
        value.map { |item| JSON.parse(canonical_json(item)) }
      else
        value
      end
      JSON.generate(normalized)
    end
  end
end
