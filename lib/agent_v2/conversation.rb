require 'json'

module AgentV2
  # Only this adapter knows the two providers' message formats.
  class Conversation
    Call = Data.define(:id, :name, :args)
    Reply = Data.define(:text, :calls, :assistant)
    class Invalid < StandardError; end

    attr_reader :messages

    def initialize(api_type, request, image: nil)
      @anthropic = api_type == 'anthropic'
      @ids = {}
      content = request.to_json
      if image
        content = [
          { type: 'image', source: { type: 'base64', media_type: image.fetch(:media_type), data: image.fetch(:data) } },
          { type: 'text', text: content }
        ]
      end
      @messages = [{ role: 'user', content: content }]
    end

    def definition(name, description, schema)
      if @anthropic
        { name: name, description: description, input_schema: schema }
      else
        { type: 'function', function: { name: name, description: description, parameters: schema } }
      end
    end

    def decode(raw)
      raise Invalid unless raw.is_a?(Hash)
      reply = @anthropic ? anthropic_reply(raw) : openai_reply(raw)
      # Reject the entire envelope before any handler sees a partial batch.
      reply.calls.each do |call|
        raise Invalid unless call.id.is_a?(String) && call.id.match?(/\A[\w.:-]{1,200}\z/) && !@ids[call.id]
        raise Invalid unless call.name.is_a?(String) && call.name.match?(/\A[\w-]{1,80}\z/)
        raise Invalid unless call.args.is_a?(Hash)

        @ids[call.id] = true
      end
      raise Invalid unless reply.text.nil? || reply.text.is_a?(String)
      reply
    rescue JSON::ParserError, KeyError, IndexError, TypeError, NoMethodError
      raise Invalid
    end

    def append(reply, observations)
      @messages << reply.assistant
      results = reply.calls.zip(observations).map do |call, result|
        if @anthropic
          { type: 'tool_result', tool_use_id: call.id, content: result.to_json }
        else
          { role: 'tool', tool_call_id: call.id, content: result.to_json }
        end
      end
      if @anthropic
        @messages << { role: 'user', content: results }
      else
        @messages.concat(results)
      end
    end

    private

    def anthropic_reply(raw)
      blocks = raw.fetch('content')
      raise Invalid unless blocks.is_a?(Array) && blocks.all?(Hash)
      raise Invalid if blocks.any? { |b| b['type'] == 'text' && !b['text'].is_a?(String) }
      calls = blocks.filter_map do |block|
        next unless block['type'] == 'tool_use'
        Call.new(block.fetch('id'), block.fetch('name'), block.fetch('input'))
      end
      raise Invalid if raw['stop_reason'] && raw['stop_reason'] != (calls.empty? ? 'end_turn' : 'tool_use')
      text = blocks.filter_map { |block| block['text'] if block['type'] == 'text' }.join("\n")
      Reply.new(text, calls, { role: 'assistant', content: blocks })
    end

    def openai_reply(raw)
      choices = raw.fetch('choices')
      raise Invalid unless choices.is_a?(Array) && choices.size == 1 && choices.first.is_a?(Hash)
      choice = choices.first
      message = choice.fetch('message')
      raise Invalid unless message.is_a?(Hash) && message['role'] == 'assistant' && !message['refusal']
      entries = message['tool_calls'] || []
      raise Invalid unless entries.is_a?(Array)
      calls = entries.map do |entry|
        raise Invalid unless entry.is_a?(Hash) && entry['type'] == 'function'
        function = entry.fetch('function')
        Call.new(entry.fetch('id'), function.fetch('name'), JSON.parse(function.fetch('arguments')))
      end
      raise Invalid if choice['finish_reason'] && choice['finish_reason'] != (calls.empty? ? 'stop' : 'tool_calls')
      Reply.new(message['content'], calls, message.slice('role', 'content', 'reasoning_content', 'tool_calls'))
    end
  end
end
