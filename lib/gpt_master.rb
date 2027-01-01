require 'httparty'
require 'json'
require 'timeout'
require_relative 'agent/error_reporter'
require_relative 'gpt_response_stream'
require_relative 'gpt_first_answer'

class GptMaster
  class BalanceError < StandardError; end
  class RefusalError < StandardError; end
  CallOutcome = Struct.new(:status, :text, :model, :stop_reason, keyword_init: true)

  MAX_RETRIES = 3
  RETRY_DELAYS = [5, 10, 20].freeze
  CACHE_BREAK_MARKER = '{CACHE_BREAK}'.freeze
  TRANSPORT_ERRORS = [Timeout::Error, IOError, SocketError, SystemCallError, OpenSSL::SSL::SSLError,
                      Net::HTTPBadResponse, Net::ProtocolError].freeze
  REFUSAL_CODES = %w[content_filter content_policy_violation refusal].freeze
  STREAM_REFUSAL_CODES = (REFUSAL_CODES + %w[content_safety_filter policy_violation safety_violation moderation_blocked]).freeze
  INCOMPLETE_STOPS = %w[length max_tokens model_context_window_exceeded tool_use tool_calls function_call pause_turn].freeze

  # Default API URLs per api_type (used when provider has no explicit api_url)
  DEFAULT_URLS = {
    'anthropic' => 'https://api.anthropic.com/v1/messages',
    'openai'    => 'https://api.openai.com/v1/chat/completions',
  }.freeze

  def initialize(messages, setting: 'main', chat_id: nil, user_uid: nil, purpose: nil, system_prompt: nil,
                 report_errors: true, record_usage: true, timeout: nil, debug_dump: true, extended_thinking: true,
                 json_schema: nil, first_answer: nil)
    cfg      = self.class.resolve_setting(setting)
    @first_answer = first_answer
    @provider = cfg[:provider]
    @api_key  = cfg[:api_key]
    @api_url  = cfg[:api_url]
    @api_type = cfg[:api_type]
    # Other chat-completions providers can reject OpenAI's strict schema option.
    @json_schema = json_schema if cfg[:provider] == 'openai' && @api_type == 'openai'
    @model    = cfg[:model]
    @max_tokens      = cfg[:max_tokens]
    @max_completion_tokens = cfg[:max_completion_tokens]
    @reasoning_effort = cfg[:reasoning_effort]
    @thinking_budget = cfg[:thinking_budget]
    @thinking        = cfg[:thinking]
    if !extended_thinking && @api_type == 'openai' && @thinking&.dig('type') == 'enabled'
      @thinking = { 'type' => 'disabled' }
      @reasoning_effort = nil
    end
    if cfg[:provider] == 'refuseless'
      raise 'Missing REFUSELESS_API_KEY' if @api_key.to_s.strip.empty?

      # Refuseless controls reasoning via reasoning_effort, including on
      # follow-up turns that explicitly disable extended thinking.
      @reasoning_effort = 'off' if @thinking&.dig('type') == 'disabled'
      @reasoning_effort ||= 'low' if @thinking&.dig('type') == 'enabled'
      @thinking = nil
    end
    @output_config   = cfg[:output_config]
    @messages        = messages
    @chat_id         = chat_id
    @user_uid        = user_uid
    @purpose         = purpose
    @system_prompt   = system_prompt
    @report_errors   = report_errors
    @record_usage    = record_usage
    @timeout         = timeout
    @debug_dump      = debug_dump
  end

  def call
    complete_text(structured: false)
  end

  # Media workers handle retries and fallback using the provider's outcome.
  def call_with_outcome
    complete_text(structured: true)
  end

  def call_raw(tools: [], progress: nil, &answer_preview)
    body = build_body
    body[:tools] = attach_tool_cache_control(tools) unless tools.empty?
    if progress
      body[:stream] = true
      body[:stream_options] = { include_usage: true } unless anthropic?
    end
    LOGGER.debug("#{tag}#call_raw [#{@model}]: #{tools.size} tools")

    retries = 0
    t0 = nil
    reply_progress = progress
    recovering_stream = false
    timeout_retry = false
    loop do
      reply_progress.checkpoint! if reply_progress.respond_to?(:checkpoint!)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      request = -> { progress ? post_streamed_request(body, progress, &answer_preview) : [post_request(body), nil] }
      response, streamed = if @first_answer
        @first_answer.measure(tag, retrying: timeout_retry, &request)
      else
        request.call
      end
      reply_progress.checkpoint! if reply_progress.respond_to?(:checkpoint!)
      took_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round
      if response.code == 200
        parsed = streamed || usable_body(response, 'call_raw', body: body, took_ms: took_ms)
        return nil unless parsed
        record_usage(parsed) if @record_usage
        stop = stop_reason(parsed)
        LOGGER.debug("#{tag}#call_raw: stop_reason=#{stop} took=#{took_ms}ms")
        dump_gpt(method: 'call_raw', body: body, response: parsed, stop: stop, took_ms: took_ms)
        if (streamed || recovering_stream) && (REFUSAL_CODES.include?(stop) || structured_refusal?(parsed))
          raise RefusalError, 'Provider declined request'
        end
        return parsed
      elsif progress && !timeout_retry && streaming_unsupported?(response)
        LOGGER.info "#{tag}#call_raw: provider declined streaming parameters, using buffered response"
        body.delete(:stream)
        body.delete(:stream_options)
        progress = nil
      elsif response.code == 529 && retries < MAX_RETRIES && !recovering_stream
        retries += 1
        delay = RETRY_DELAYS[retries - 1]
        LOGGER.warn "#{tag}#call_raw: overloaded, retry #{retries}/#{MAX_RETRIES} in #{delay}s"
        sleep delay
      else
        detail = log_error_details? ? error_message(response) : 'provider error'
        LOGGER.error "#{tag}#call_raw: #{response.code} #{detail}"
        raise BalanceError, 'LLM provider balance unavailable' if response.code == 402
        raise RefusalError, 'Provider declined request' if refusal_reason(response)
        report_provider_error('call_raw', response.code, detail)
        return nil
      end
    rescue GptFirstAnswer::Expired
      reply_progress.checkpoint! if reply_progress.respond_to?(:checkpoint!)
      raise if recovering_stream || retries.positive? || !@first_answer.retry!

      LOGGER.warn "#{tag}#call_raw: first answer timeout, retrying once without reasoning"
      timeout_retry = recovering_stream = true
      body = without_reasoning(body)
    rescue GptResponseStream::InvalidToolArguments
      raise if recovering_stream
      # No tool has been dispatched. Discard the entire malformed turn.
      LOGGER.warn "#{tag}#call_raw: invalid tool arguments; retrying stream once"
      recovering_stream = true
    rescue GptResponseStream::ProviderError => e
      codes = e.codes
      if codes.intersect?(STREAM_REFUSAL_CODES) || e.details['message'].to_s.match?(/content safety filter|content policy violation/i)
        raise RefusalError, 'Provider declined request'
      end
      raise unless !timeout_retry && progress && tools.empty? && e.before_output && recoverable_stream_error?(e)

      LOGGER.warn "#{tag}#call_raw: provider stream failed before answer text; trying one buffered request"
      body.delete(:stream)
      body.delete(:stream_options)
      progress = nil
      recovering_stream = true
    end
  rescue GptResponseStream::Invalid => e
    took_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round
    LOGGER.warn "#{tag}#call_raw: #{e.message} took=#{took_ms}ms"
    report_provider_error('call_raw', 200, e.message) unless e.is_a?(GptResponseStream::InvalidToolArguments)
    dump_gpt(method: 'call_raw', body: body, response: { 'unusable_200' => e.message }, stop: nil, took_ms: took_ms)
    nil
  rescue StandardError => e
    raise unless transport_error?(e)

    LOGGER.warn "#{tag}#call_raw: transport error #{e.class}"
    report_provider_error('call_raw', nil, "transport error #{e.class}")
    nil
  end

  class << self
    def ask(text, prompt:, setting: 'main', chat_id: nil, user_uid: nil, purpose: 'ask')
      content = prompt.gsub('{REQUEST}', text)
      new([{ role: 'user', content: content }],
          setting: setting, chat_id: chat_id, user_uid: user_uid, purpose: purpose).call
    end

    # Split a rendered prompt on CACHE_BREAK_MARKER.
    # Returns [system_prompt, user_content]. If no marker, system_prompt is nil.
    def split_cache_break(content)
      return [nil, content] unless content.include?(CACHE_BREAK_MARKER)
      prefix, suffix = content.split(CACHE_BREAK_MARKER, 2)
      [prefix.strip, suffix.strip]
    end

    # Resolve a named setting into a flat config hash
    def resolve_setting(name)
      cfg = Settings.chat_gpt
      setting = cfg['settings'][name] || raise("Unknown chat_gpt setting: #{name}")
      provider_name = setting['provider']
      provider = cfg['providers'][provider_name] || raise("Unknown chat_gpt provider: #{provider_name}")
      completion_options = setting.dig('completion_options', provider_name) || {}

      {
        provider:        provider_name,
        api_key:         provider['api_key'],
        api_type:        provider['api_type'] || provider_name,
        api_url:         provider['api_url'] || DEFAULT_URLS[provider['api_type'] || provider_name],
        model:           setting['model'],
        max_tokens:      setting['max_tokens'],
        max_completion_tokens: completion_options['max_completion_tokens'],
        reasoning_effort: completion_options['reasoning_effort'],
        thinking_budget: setting['thinking_budget'],
        thinking:        setting['thinking'],
        output_config:   setting['output_config'],
      }
    end
  end

  private

  def complete_text(structured:)
    body = build_body
    LOGGER.debug("#{tag}#call [#{@model}]: request #{@messages.map { |m| m[:content].to_s.length }.sum} chars")

    retries = 0
    loop do
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        response = post_request(body)
      rescue StandardError => e
        raise unless structured && transport_error?(e)

        LOGGER.warn "#{tag}#call: transport error #{e.class}"
        report_provider_error('call', nil, "transport error #{e.class}")
        return CallOutcome.new(status: :transport_error, model: @model)
      end
      took_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round

      if response.code == 200
        parsed = usable_body(response, 'call', body: body, took_ms: took_ms, keep_refusal: structured)
        return structured ? CallOutcome.new(status: :invalid, model: @model) : 'жпт не жпт' unless parsed

        record_usage(parsed) if @record_usage
        stop = stop_reason(parsed)
        result = structured ? text_call_outcome(parsed, stop) : extract_content(parsed)
        text = structured ? result.text : result
        LOGGER.debug("#{tag}#call: stop=#{stop} reply=#{text.to_s.length} chars took=#{took_ms}ms")
        dump_gpt(method: 'call', body: body, response: parsed, stop: stop, took_ms: took_ms)
        return result
      elsif response.code == 529 && !structured && retries < MAX_RETRIES
        retries += 1
        delay = RETRY_DELAYS[retries - 1]
        LOGGER.warn "#{tag}#call: overloaded, retry #{retries}/#{MAX_RETRIES} in #{delay}s"
        sleep delay
      else
        error = error_payload(response)
        if structured && (refusal = refusal_reason(response, error))
          LOGGER.warn "#{tag}#call: HTTP #{response.code} refused (#{refusal})"
          return CallOutcome.new(status: :refused, model: @model, stop_reason: refusal)
        end
        detail = log_error_details? ? (error['message'] || response.body) : 'provider error'
        LOGGER.error "#{tag}#call: #{response.code} #{detail}"
        report_provider_error('call', response.code, detail)
        return structured ? CallOutcome.new(status: :provider_error, model: @model) : 'жпт не жпт'
      end
    end
  end

  def transport_error?(error)
    TRANSPORT_ERRORS.any? { |type| error.is_a?(type) } ||
      (defined?(SOCKSError) && error.is_a?(SOCKSError))
  end

  def post_request(body, &consume)
    timeout = @timeout || 300
    request = -> { HTTParty.post(@api_url, body: body.to_json, headers: headers, timeout: timeout, &consume) }
    @timeout || consume ? Timeout.timeout(timeout) { request.call } : request.call
  end

  def without_reasoning(body)
    retry_body = body.except(:reasoning_effort, :thinking)
    if @provider == 'refuseless'
      retry_body[:reasoning_effort] = 'off'
    elsif anthropic? || @provider == 'deepseek' || body.key?(:thinking)
      retry_body[:thinking] = { type: 'disabled' }
      retry_body.delete(:output_config) if anthropic?
    elsif body.key?(:reasoning_effort)
      retry_body[:reasoning_effort] = 'none'
    end
    retry_body
  end

  def post_streamed_request(body, progress, &answer_preview)
    progress.checkpoint! if progress.respond_to?(:checkpoint!)
    answer_preview&.call(nil)
    progress.call(:thinking)
    stream = nil
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = post_request(body) do |fragment|
      progress.checkpoint! if progress.respond_to?(:checkpoint!)
      next unless fragment.code == 200 && fragment.http_response.content_type == 'text/event-stream'

      unless stream
        took_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
        LOGGER.debug "#{tag}#call_raw: first stream fragment after #{took_ms}ms"
        stream = GptResponseStream.new(anthropic: anthropic?, progress: progress, &answer_preview)
      end
      stream.feed(fragment) { |parsed| @first_answer&.fragment(parsed) }
    end
    progress.checkpoint! if progress.respond_to?(:checkpoint!)
    LOGGER.debug "#{tag}#call_raw: received a buffered response to a stream request" if response.code == 200 && !stream
    [response, stream&.result]
  rescue GptResponseStream::InvalidToolArguments
    record_usage('usage' => stream.usage) if @record_usage && stream.usage
    raise GptResponseStream::Invalid, 'invalid incomplete turn' unless stream.tool_completion?
    raise
  end

  def streaming_unsupported?(response)
    return false unless [400, 422].include?(response.code)

    error = error_payload(response)
    message = error['message'].to_s
    %w[stream stream_options].include?(error['param']) ||
      (message.match?(/\bstream(?:_options|ing)?\b/i) &&
        message.match?(/\b(?:unsupported|unknown|unrecognized|unexpected|not supported)\b/i))
  end

  def recoverable_stream_error?(error)
    return false if error.details['message'].to_s.match?(/rate[ _-]?limit|too many requests/i)
    return false if error.codes.any? do |code|
      code.match?(/\A4\d\d\z|invalid_request|authenticat|unauthori[sz]|permission|forbidden|not_found|rate.?limit|quota|billing|balance|payment_required|context_length/)
    end

    error.codes.any? { |code| %w[500 502 503 504 529 server_error internal_server_error overloaded_error service_unavailable].include?(code) }
  end

  def text_call_outcome(parsed, stop)
    model = parsed['model']
    model = @model unless model.is_a?(String) && !model.empty?
    if REFUSAL_CODES.include?(stop) || structured_refusal?(parsed)
      return CallOutcome.new(status: :refused, model: model, stop_reason: stop)
    end

    if anthropic?
      blocks = parsed['content']
      valid_content = blocks.all? { |block| block.is_a?(Hash) && (block['type'] != 'text' || block['text'].is_a?(String)) }
      text = blocks.filter_map { |block| block['text'] if block['type'] == 'text' }.join if valid_content
    else
      message = parsed.dig('choices', 0, 'message')
      valid_content = message.key?('content')
      text = message['content']
    end
    status = if !valid_content || INCOMPLETE_STOPS.include?(stop) || (!text.nil? && !text.is_a?(String))
      :invalid
    elsif text.to_s.strip.empty?
      :blank
    else
      :ok
    end
    CallOutcome.new(status: status, text: text.is_a?(String) ? text : nil, model: model, stop_reason: stop)
  end

  def structured_refusal?(parsed)
    if anthropic?
      parsed['content'].any? { |block| block.is_a?(Hash) && block['type'] == 'refusal' }
    else
      refusal = parsed.dig('choices', 0, 'message', 'refusal')
      refusal.is_a?(String) && !refusal.strip.empty?
    end
  end

  def anthropic?
    @api_type == 'anthropic'
  end

  def headers
    if anthropic?
      {
        'Content-Type'      => 'application/json',
        'x-api-key'         => @api_key,
        'anthropic-version' => '2023-06-01',
      }
    else
      {
        'Content-Type'  => 'application/json',
        'Authorization' => "Bearer #{@api_key}",
      }
    end
  end

  def build_body
    if anthropic?
      body = {
        model:      @model,
        messages:   @messages,
        max_tokens: @max_tokens || 16000,
      }
      if @system_prompt && !@system_prompt.empty?
        body[:system] = [{ type: 'text', text: @system_prompt, cache_control: { type: 'ephemeral' } }]
      end
      # New-style: explicit `thinking:` hash from config (e.g. {type: 'adaptive'} for Opus 4.7).
      # Legacy: `thinking_budget:` maps to the enabled+budget_tokens shape.
      if @thinking
        body[:thinking] = symbolize(@thinking)
      elsif @thinking_budget
        body[:thinking] = { type: 'enabled', budget_tokens: @thinking_budget }
      end
      body[:output_config] = symbolize(@output_config) if @output_config
      body
    else
      # Callers (Agent::Runner, ImageGenTaskHandler) build vision content blocks
      # in Anthropic shape: {type: 'image', source: {type: 'base64', media_type:, data:}}.
      # Translate to OpenAI shape for openai-compat providers (DeepSeek, Grok,
      # OpenAI itself): {type: 'image_url', image_url: {url: 'data:<mt>;base64,<data>'}}.
      messages = convert_vision_blocks_for_openai(@messages)
      if @system_prompt && !@system_prompt.empty?
        messages = [{ role: 'system', content: @system_prompt }] + messages
      end
      body = {
        model:    @model,
        messages: messages,
      }
      # Without it the provider default applies: DeepSeek V4 thinking stops at
      # 65,536 output tokens, and reasoning counts toward that (prod 2026-08-16:
      # a reasoning loop burned all 65,536 with empty content, ~6.5 min of
      # blocked bot loop). xAI still accepts max_tokens (deprecated alias of
      # max_completion_tokens) but excludes reasoning from it.
      if @max_completion_tokens
        body[:max_completion_tokens] = @max_completion_tokens
      elsif @max_tokens
        body[:max_tokens] = @max_tokens
      end
      body[:response_format] = { type: 'json_schema', json_schema: @json_schema } if @json_schema
      body[:reasoning_effort] = @reasoning_effort if @reasoning_effort
      # DeepSeek V4-Pro accepts the same `thinking: {type: enabled}` shape we
      # use for Anthropic. Vanilla OpenAI chat-completions and Grok ignore
      # unknown body keys, so a `thinking:` config on those providers is a
      # no-op (not a 400). Caveat: stricter endpoints (Azure OpenAI strict
      # mode, OpenAI /v1/responses) DO reject unknown keys — gate per-provider
      # if we ever route this setting at one of those.
      # reasoning_content in the response rides along automatically via
      # build_assistant_message in agent runner (returns the whole
      # choices[0].message hash) — required for multi-turn tool flows per
      # DeepSeek docs.
      body[:thinking] = symbolize(@thinking) if @thinking
      body
    end
  end

  def attach_tool_cache_control(tools)
    return tools unless anthropic? && tools.is_a?(Array) && !tools.empty?
    cached = tools.map { |t| t.is_a?(Hash) ? t.dup : t }
    last = cached.last
    cached[-1] = last.merge(cache_control: { type: 'ephemeral' }) if last.is_a?(Hash)
    cached
  end

  # Translate Anthropic-format vision content blocks to OpenAI-format.
  # Anthropic: {type: 'image', source: {type: 'base64', media_type:, data:}}
  # OpenAI:    {type: 'image_url', image_url: {url: 'data:<media_type>;base64,<data>'}}
  # Plain text blocks and string-content messages pass through unchanged.
  # No-op for messages that contain no image blocks (most agent calls).
  def convert_vision_blocks_for_openai(messages)
    messages.map do |m|
      content = m[:content] || m['content']
      next m unless content.is_a?(Array)
      converted = content.map do |block|
        next block unless block.is_a?(Hash)
        type = block[:type] || block['type']
        next block unless type == 'image'
        src        = block[:source] || block['source'] || {}
        media_type = src[:media_type] || src['media_type'] || 'image/jpeg'
        data       = src[:data]       || src['data']       || ''
        { type: 'image_url', image_url: { url: "data:#{media_type};base64,#{data}" } }
      end
      # Preserve original key style (symbol or string) on the message hash itself.
      m.key?(:content) ? m.merge(content: converted) : m.merge('content' => converted)
    end
  end

  # YAML loads config hashes with string keys; Anthropic expects symbols via to_json either way,
  # but we normalize to symbols for consistency with the rest of the body hash.
  def symbolize(obj)
    case obj
    when Hash  then obj.each_with_object({}) { |(k, v), h| h[k.to_sym] = symbolize(v) }
    when Array then obj.map { |v| symbolize(v) }
    else obj
    end
  end

  # Best-effort error string for the non-200 log line. A provider error body
  # is usually JSON ({"error": {"message": ...}}), but some providers (notably
  # Grok/xAI on certain failures) return a bare string or a JSON string literal,
  # which HTTParty parses into a Ruby String. Calling #dig on that raised
  # `TypeError: String does not have #dig method`, turning a routine API failure
  # into an unhandled crash. Only dig when the parsed body is actually a Hash.
  # `parsed_response` itself can also raise (HTTParty does not rescue
  # JSON::ParserError, so a non-JSON body — HTML 502, plain-text proxy error —
  # under a JSON content-type blows up here too); swallow that and fall back to
  # the raw body so this log line can never crash the request it's reporting on.
  def error_message(response)
    error_payload(response)['message'] || response.body
  end

  def refusal_reason(response, error = error_payload(response))
    return unless response.code.between?(400, 499) && response.code != 402

    code = [error['code'], error['type']].find { |value| REFUSAL_CODES.include?(value) }
    return code if code
    message = error['message'] || response.body
    'content_filter' if response.code == 400 && message.to_s.strip.casecmp?('The request was rejected by a content safety filter.')
  end

  def error_payload(response)
    parsed = response.parsed_response
    error = parsed['error'] if parsed.is_a?(Hash)
    error.is_a?(Hash) ? error : {}
  rescue StandardError
    {}
  end

  # A 200 isn't proof of a usable reply. Prod 2026-09-02: a call returned 200
  # after 317 s with a body that wasn't a JSON object, and `.dig` on it crashed
  # the agent turn. Returns the parsed Hash, or nil (logged) when the body is
  # unparseable, not a Hash, or lacks the provider's `content` / `choices`.
  # The rejected body also goes to gpt.log (truncated) with the request.
  def usable_body(response, method, body:, took_ms:, keep_refusal: false)
    problem = nil
    parsed = begin
      response.parsed_response
    rescue StandardError => e
      problem = "unparseable body (#{e.class})"
      nil
    end
    unless problem
      return parsed if keep_refusal && parsed.is_a?(Hash) && REFUSAL_CODES.include?(stop_reason(parsed))

      usable = if anthropic?
        parsed.is_a?(Hash) && parsed['content'].is_a?(Array)
      else
        parsed.is_a?(Hash) && parsed['choices'].is_a?(Array) && parsed['choices'].first.is_a?(Hash) &&
          parsed['choices'].first['message'].is_a?(Hash)
      end
      return parsed if usable
      problem = "no #{anthropic? ? 'content' : 'choices[0].message'}"
    end
    raw = @debug_dump ? response.body.to_s : ''
    suffix = log_error_details? && !raw.empty? ? ": #{raw[0, 300]}" : ''
    LOGGER.error "#{tag}##{method}: 200 with #{problem} took=#{took_ms}ms#{suffix}"
    report_provider_error(method, 200, "#{problem}#{suffix}")
    dump_gpt(method: method, body: body, response: { 'unusable_200' => problem,
                                                     'body' => raw[0, 2000] }, stop: nil, took_ms: took_ms)
    nil
  end

  def log_error_details?
    @purpose != 'agent' && @debug_dump && Settings.chat_gpt.fetch('debug_log', true)
  end

  def report_provider_error(method, status, detail)
    return unless @chat_id && @report_errors
    # An event would call the same unfunded provider and cannot explain the
    # original failure. The caller already receives its normal fallback.
    return if status == 402 || @purpose == 'knowledge_review'
    Agent::ErrorReporter.report(
      chat_id: @chat_id,
      source: "gpt_master.#{method}",
      error: "provider=#{@model} status=#{status} #{detail}"
    )
  end

  def stop_reason(parsed)
    return parsed['stop_reason'] if anthropic?

    choices = parsed['choices']
    choice = choices.first if choices.is_a?(Array)
    choice['finish_reason'] if choice.is_a?(Hash)
  end

  def extract_content(response)
    if anthropic?
      text_block = response['content'].find { |b| b['type'] == 'text' }
      text_block&.dig('text')
    else
      response['choices'][0]['message']['content']
    end
  end

  def record_usage(response)
    usage = extract_usage(response)
    return unless usage
    cost = ApiUsage.compute_cost(@model, usage) rescue BigDecimal('0')
    LOGGER.info format(
      "%s usage [%s]: in=%d out=%d cache_r=%d cache_w=%d cost=$%.4f purpose=%s user=%s",
      tag, @model,
      usage[:input], usage[:output], usage[:cache_read], usage[:cache_write],
      (cost / 100.0).to_f, @purpose || '-', @user_uid || '-'
    )
    ApiUsage.record(model: @model, purpose: @purpose || 'unknown', usage: usage,
                    chat_id: @chat_id, user_uid: @user_uid)
  rescue => e
    LOGGER.warn "#{tag} telemetry failed: #{e.class}: #{e.message}"
  end

  def tag
    "[chat=#{@chat_id || '-'}] #{self.class.name}"
  end

  # NDJSON dump of the full request + response to GPT_LOGGER (log/gpt.log).
  # Gated on Settings.chat_gpt['debug_log'] (default true). Safe no-op if
  # GPT_LOGGER isn't set (e.g. during tests / standalone scripts).
  def dump_gpt(method:, body:, response:, stop:, took_ms:)
    return unless @debug_dump
    return unless defined?(GPT_LOGGER) && GPT_LOGGER
    return if Settings.chat_gpt.key?('debug_log') && !Settings.chat_gpt['debug_log']
    usage = extract_usage(response) || {}
    GPT_LOGGER.info JSON.dump(
      ts:      Time.now.utc.iso8601,
      chat:    @chat_id,
      user:    @user_uid,
      purpose: @purpose,
      method:  method,
      model:   @model,
      stop:    stop,
      took_ms: took_ms,
      usage:   usage,
      request: {
        system:   body[:system],
        messages: redact_image_blocks(body[:messages]),
        tools:    body[:tools]&.map { |t| t.is_a?(Hash) ? (t[:name] || t['name'] || t.dig(:function, :name) || t.dig('function', 'name')) : t }
      },
      response: response
    )
  rescue => e
    LOGGER.warn "#{tag} gpt dump failed: #{e.class}: #{e.message}"
  end

  # Replace base64 image payloads with a size stub before dumping to
  # gpt.log — a single photo is megabytes of base64 PER CALL (the image
  # rides every iteration of the agent loop), which would blow through the
  # log rotation budget while carrying zero debugging value. Covers both
  # the Anthropic shape (sent to anthropic providers) and the OpenAI
  # data-URI shape (post-conversion, openai-compat providers).
  def redact_image_blocks(messages)
    return messages unless messages.is_a?(Array)
    messages.map do |m|
      content = m.is_a?(Hash) ? (m[:content] || m['content']) : nil
      next m unless content.is_a?(Array)
      redacted = content.map do |b|
        next b unless b.is_a?(Hash)
        case b[:type] || b['type']
        when 'image'
          src  = b[:source] || b['source'] || {}
          data = (src[:data] || src['data']).to_s
          { type: 'image', source: { type: 'base64',
                                     media_type: src[:media_type] || src['media_type'],
                                     data: "<#{data.bytesize} bytes redacted>" } }
        when 'image_url'
          url = (b.dig(:image_url, :url) || b.dig('image_url', 'url')).to_s
          { type: 'image_url', image_url: { url: "<data-uri #{url.bytesize} bytes redacted>" } }
        else
          b
        end
      end
      m.key?(:content) ? m.merge(content: redacted) : m.merge('content' => redacted)
    end
  end

  def extract_usage(response)
    u = response['usage']
    return nil unless u.is_a?(Hash)
    if anthropic?
      {
        input:       u['input_tokens'].to_i,
        output:      u['output_tokens'].to_i,
        cache_read:  u['cache_read_input_tokens'].to_i,
        cache_write: u['cache_creation_input_tokens'].to_i,
      }
    else
      cached = u.dig('prompt_tokens_details', 'cached_tokens').to_i
      prompt = u['prompt_tokens'].to_i
      completion = u['completion_tokens'].to_i
      total = u['total_tokens'].to_i
      # If the API exposes total and it's larger than prompt+completion, the
      # provider has split reasoning_tokens (or another output category) out of
      # completion_tokens. Re-derive output as `total - prompt` so reasoning is
      # billed alongside visible completion. DeepSeek V4 today folds reasoning
      # INTO completion_tokens (verified empirically: total == prompt + completion),
      # so this branch is a no-op there. Costs nothing today, prevents silent
      # under-counting if DeepSeek (or another openai-compat provider) ever
      # adopts the OpenAI o-series convention.
      output = (total > prompt + completion) ? (total - prompt) : completion
      {
        input:       prompt - cached,
        output:      output,
        cache_read:  cached,
        cache_write: 0,
      }
    end
  end
end
