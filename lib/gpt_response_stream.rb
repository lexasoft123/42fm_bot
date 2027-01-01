require 'json'

# Reconstructs the same response shape as a buffered completion so tool
# execution, evidence checks, and telemetry still consume a complete turn.
class GptResponseStream
  attr_reader :output_kind, :reasoning_chars
  class Invalid < StandardError; end
  class InvalidToolArguments < Invalid; end
  class ProviderError < Invalid
    attr_reader :details, :codes, :before_output

    def initialize(event, before_output:)
      super('provider returned a stream error')
      error = event['error'] || event
      @details = error.is_a?(Hash) ? error : { 'message' => error }
      @codes = [event, @details].flat_map { |part| part.values_at('code', 'type', 'status', 'status_code') }
                                .compact.map { |value| value.to_s.downcase }.uniq
      @before_output = before_output
    end
  end

  def initialize(anthropic:, progress:, &answer_preview)
    @anthropic = anthropic
    @progress = progress
    @answer_preview = answer_preview
    @phase = :thinking
    @buffer = ''.b
    @data = []
    @response = {}
    @message = { 'role' => 'assistant', 'content' => nil }
    @tools = {}
    @blocks = {}
    @open_blocks = {}
    @done = false
    @reasoning_chars = 0
  end

  def feed(fragment)
    @preview_changed = false
    @buffer << fragment.to_s.b
    while (newline = @buffer.index("\n"))
      line = @buffer.slice!(0..newline).chomp
      if line.empty?
        receive(@data.join("\n")) unless @data.empty?
        @data.clear
      elsif line.start_with?('data:')
        @data << line.delete_prefix('data:').delete_prefix(' ')
      end
    end
    yield self if block_given?
    @answer_preview.call(preview_text) if @answer_preview && @preview_changed
    @progress.call(@phase) unless @done
  end

  def tool_completion?
    @anthropic ? @response['stop_reason'] == 'tool_use' : @finish_reason == 'tool_calls' && @message['refusal'].to_s.empty?
  end

  def usage
    @response['usage']
  end

  def result
    raise Invalid, 'incomplete event stream' unless @done && @buffer.empty? && @data.empty?

    if @anthropic
      unless @message_started && @response['stop_reason'].is_a?(String) && @open_blocks.empty?
        raise Invalid, 'incomplete message blocks'
      end
      @blocks.each_value do |block|
        next unless block['type'] == 'tool_use'
        input = block['input']
        block['input'] = parse_arguments(input) if input.is_a?(String)
        raise InvalidToolArguments, 'invalid tool arguments' unless block['input'].is_a?(Hash)
      end
      @response.merge('content' => @blocks.sort.map(&:last))
    else
      raise Invalid, 'missing finish reason' unless @finish_reason.is_a?(String)

      tools = @tools.sort.map(&:last)
      tools.each do |tool|
        id, function = tool.values_at('id', 'function')
        raise Invalid, 'incomplete tool call' if id.empty? || function['name'].empty?
        parse_arguments(function['arguments'])
      end
      @message['tool_calls'] = tools unless tools.empty?
      @response.merge('choices' => [{ 'message' => @message, 'finish_reason' => @finish_reason }])
    end
  end

  private

  def parse_arguments(input)
    parsed = JSON.parse(input)
    raise InvalidToolArguments, 'invalid tool arguments' unless parsed.is_a?(Hash)
    parsed
  rescue JSON::ParserError
    raise InvalidToolArguments, 'invalid tool arguments'
  end

  def receive(data)
    raise Invalid, 'event after stream completion' if @done
    if data == '[DONE]' && !@anthropic
      @done = true
      return
    end

    event = JSON.parse(data.force_encoding(Encoding::UTF_8))
    raise Invalid, 'invalid event' unless event.is_a?(Hash)
    if event['error'] || event['type'] == 'error'
      raise ProviderError.new(event, before_output: !output_started?)
    end

    @anthropic ? receive_anthropic(event) : receive_openai(event)
  rescue JSON::ParserError, TypeError, NoMethodError
    raise Invalid, 'invalid event data'
  end

  def output_started?
    if @anthropic
      return true if @response['stop_reason']

      @blocks.values.any? do |block|
        case block['type']
        when 'thinking', 'redacted_thinking' then false
        when 'text' then !block['text'].to_s.empty?
        else true
        end
      end
    else
      @finish_reason || !@tools.empty? || !@message['content'].to_s.empty? || !@message['refusal'].to_s.empty?
    end
  end

  def receive_openai(event)
    %w[id model usage].each { |key| @response[key] = event[key] if event[key] }
    choice = event['choices']&.find { |item| item['index'] == 0 }
    return unless choice

    @finish_reason = choice['finish_reason'] if choice['finish_reason']
    delta = choice['delta'] || {}
    @output_kind ||= :refusal if !delta['refusal'].to_s.empty? || %w[content_filter refusal content_policy_violation].include?(@finish_reason)
    @output_kind ||= :tool if Array(delta['tool_calls']).any?
    @output_kind ||= :answer unless delta['content'].to_s.strip.empty?
    %w[content reasoning_content refusal].each do |key|
      append(@message, key, delta[key]) if delta[key].is_a?(String)
    end
    @preview_changed ||= delta['content'].to_s != '' || delta['refusal'].to_s != '' || Array(delta['tool_calls']).any?
    @preview_changed ||= %w[content_filter content_policy_violation refusal tool_calls function_call].include?(@finish_reason)
    @phase = :answer unless delta['content'].to_s.empty?
    @phase = :thinking unless delta['reasoning_content'].to_s.empty?
    (delta['tool_calls'] || []).each do |fragment|
      index = index_for(fragment)
      tool = @tools[index] ||= { 'id' => '', 'type' => 'function', 'function' => { 'name' => '', 'arguments' => '' } }
      append(tool, 'id', fragment['id'])
      function = fragment['function'] || {}
      append(tool['function'], 'name', function['name'])
      append(tool['function'], 'arguments', function['arguments'])
    end
  end

  def receive_anthropic(event)
    case event['type']
    when 'message_start'
      message = event.fetch('message')
      raise Invalid, 'invalid message start' if @message_started || !message.is_a?(Hash)

      @response = message.dup
      @message_started = true
    when 'content_block_start'
      index = index_for(event)
      raise Invalid, 'duplicate block' if @blocks[index]

      @blocks[index] = event.fetch('content_block').dup
      block = @blocks[index]
      @output_kind ||= :tool if block['type'] == 'tool_use'
      @output_kind ||= :answer if block['type'] == 'text' && !block['text'].to_s.strip.empty?
      @reasoning_chars += block['thinking'].to_s.size if block['type'] == 'thinking'
      @preview_changed ||= %w[text tool_use].include?(@blocks[index]['type'])
      @open_blocks[index] = +''
    when 'content_block_delta'
      index = index_for(event)
      raise Invalid, 'delta outside a block' unless @open_blocks.key?(index)

      apply_anthropic_delta(@blocks[index], @open_blocks[index], event.fetch('delta'))
    when 'content_block_stop'
      index = index_for(event)
      input = @open_blocks.delete(index)
      raise Invalid, 'missing block start' unless input

      @blocks[index]['input'] = input unless input.empty?
    when 'message_delta'
      @response.merge!(event.fetch('delta'))
      @output_kind ||= :refusal if @response['stop_reason'] == 'refusal'
      @preview_changed ||= %w[refusal tool_use].include?(@response['stop_reason'])
      (@response['usage'] ||= {}).merge!(event['usage']) if event['usage']
    when 'message_stop'
      @done = true
    end
  rescue KeyError
    raise Invalid, 'incomplete message event'
  end

  def apply_anthropic_delta(block, input, delta)
    case delta['type']
    when 'text_delta'
      @output_kind ||= :answer unless delta['text'].to_s.strip.empty?
      append(block, 'text', delta['text'])
      @preview_changed = true
      @phase = :answer
    when 'thinking_delta'
      append(block, 'thinking', delta['thinking'])
      @phase = :thinking
    when 'signature_delta'
      append(block, 'signature', delta['signature'])
    when 'input_json_delta'
      input << delta.fetch('partial_json')
    end
  end

  def preview_text
    if @anthropic
      return if %w[refusal tool_use].include?(@response['stop_reason'])
      return unless @blocks.values.all? { |block| %w[text thinking redacted_thinking].include?(block['type']) }

      @blocks.sort.filter_map { |_, block| block['text'] if block['type'] == 'text' }.join("\n")
    else
      return unless @tools.empty? && @message['refusal'].to_s.empty?
      return if %w[content_filter content_policy_violation refusal tool_calls function_call].include?(@finish_reason)

      @message['content']&.dup
    end
  end

  def index_for(event)
    index = event['index']
    raise Invalid, 'invalid block index' unless index.is_a?(Integer) && index >= 0

    index
  end

  def append(target, key, part)
    return if part.nil?
    raise Invalid, 'invalid text fragment' unless part.is_a?(String)
    @reasoning_chars += part.length if key == 'thinking' || key == 'reasoning_content'

    (target[key] ||= +'') << part
  end
end
