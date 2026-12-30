require 'json'

module AgentV2
  # Validate provider envelopes before dispatching any proposed calls.
  class Conversation
    Call = Data.define(:id, :name, :args)
    Reply = Data.define(:text, :calls, :assistant)
    class Invalid < StandardError; end

    def initialize(api_type)
      @ids = {}
      @anthropic = api_type == 'anthropic'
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
        raise Invalid unless call.id.is_a?(String) && call.id.match?(/\A[^\s[:cntrl:]]{1,200}\z/) && !@ids[call.id]
        raise Invalid unless call.name.is_a?(String) && call.name.match?(/\A[\w-]{1,80}\z/)
        raise Invalid unless call.args.is_a?(Hash)

        @ids[call.id] = true
      end
      raise Invalid unless reply.text.nil? || reply.text.is_a?(String)
      calls = reply.calls.map { |c| { id: c.id, name: c.name, input: c.args } }
      Reply.new(reply.text, calls, reply.assistant)
    rescue JSON::ParserError, KeyError, IndexError, TypeError, NoMethodError
      raise Invalid
    end

    def tool_result(id, text)
      if @anthropic
        { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: text }] }
      else
        { role: 'tool', tool_call_id: id, content: text }
      end
    end

    def group_results(messages, start)
      return unless @anthropic && messages.size > start + 1

      blocks = messages.slice!(start..).flat_map { |result| result.fetch(:content) }
      messages << { role: 'user', content: blocks }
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
      raise Invalid if calls.any? && raw['stop_reason'] && raw['stop_reason'] != 'tool_use'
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
      raise Invalid if calls.any? && choice['finish_reason'] && choice['finish_reason'] != 'tool_calls'
      Reply.new(message['content'], calls, message.slice('role', 'content', 'reasoning_content', 'tool_calls'))
    end
  end
end
