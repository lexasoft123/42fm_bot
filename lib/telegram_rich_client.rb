require 'net/http'
require 'json'
require 'uri'
require_relative 'task_handlers/task_delivery_errors'

# Minimal client for Telegram's Rich Messages API (Bot API 10.1, June 2026):
# sends a message via `sendRichMessage` using the Rich Markdown field (GitHub
# Flavored Markdown — which our LLM already emits).
#
# Final delivery needs short per-call timeouts and the raw acknowledgement
# to distinguish a rejected send from one Telegram may already have accepted.
# Progressive replies edit the same message through `editMessageText`.
# It's a plain Net::HTTP POST, so on prod it rides the socksify-patched proxy
# automatically, same as every other outbound request.
class TelegramRichClient
  class Error < StandardError; end
  # Definitely NOT delivered (over-length, ok:false, connection failure) —
  # the caller may safely fall back to a classic sendMessage.
  class Rejected < Error; end
  class FormattingRejected < Rejected; end
  class Uneditable < Rejected; end

  class RateLimited < Rejected
    attr_reader :retry_after

    def initialize(retry_after)
      @retry_after = retry_after
      super('Telegram edit rate limit reached')
    end
  end
  # Possibly delivered: the request went out but the response never arrived
  # (read timeout / unknown transport state). The caller must NOT fall back, or
  # it risks a DUPLICATE message in the chat.
  class Ambiguous < Error; end

  API_BASE        = 'https://api.telegram.org'
  MAX_CHARS       = 32_768            # Rich message text limit (UTF-8 characters)
  DEFAULT_TIMEOUT = 4                 # seconds — keep short; runs on the single-threaded loop

  def initialize(token:, timeout: DEFAULT_TIMEOUT, base_url: API_BASE, http_post: nil, persistent: false)
    @token    = token.to_s
    @timeout  = timeout
    @base_url = base_url
    @http_post = http_post           # injectable for tests: ->(url, json_body) { response_body_string }
    @persistent = persistent
    raise Error, 'missing telegram token' if @token.empty?
  end

  # Sends a Rich Message and returns the parsed `result` (a Message Hash) on
  # success (`ok:true`). Raises Rejected (safe to fall back) or Ambiguous (do
  # NOT fall back — may already be delivered) on failure. Length is counted in
  # CHARACTERS, not bytes: this is a Cyrillic bot (~2 bytes/char), so a byte
  # limit would sideline ~16k-char messages that are well under Telegram's
  # 32768-*char* rich limit.
  def send_rich(chat_id:, markdown:, message_thread_id: nil, reply_to_message_id: nil,
                skip_entity_detection: false)
    rich = markdown_payload(markdown)
    rich[:skip_entity_detection] = true if skip_entity_detection
    send_payload(chat_id, rich, message_thread_id, reply_to_message_id)
  end

  def send_literal(chat_id:, text:, message_thread_id: nil, reply_to_message_id: nil)
    send_payload(chat_id, literal_payload(text), message_thread_id, reply_to_message_id)
  end

  def edit_rich(chat_id:, message_id:, markdown:, reply_markup: nil)
    edit_payload(chat_id, message_id, markdown_payload(markdown), reply_markup)
  end

  def send_preview(chat_id:, text:, message_thread_id: nil, reply_to_message_id: nil, reply_markup: nil)
    send_payload(chat_id, preview_payload(text), message_thread_id, reply_to_message_id, reply_markup: reply_markup)
  end

  def edit_preview(chat_id:, message_id:, text:, reply_markup: nil)
    edit_payload(chat_id, message_id, preview_payload(text), reply_markup)
  end

  def close
    connection, @connection = @connection, nil
    connection.finish if connection&.started?
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil
  end

  # Bypass Markdown parsing on a definite formatting error. Keep the whole
  # literal reply behind a spoiler since malformed markup may hide its bounds.
  def edit_literal(chat_id:, message_id:, text:, reply_markup: nil)
    edit_payload(chat_id, message_id, literal_payload(text), reply_markup)
  end

  private

  def edit_payload(chat_id, message_id, rich_message, reply_markup)
    body = { chat_id: chat_id, message_id: message_id, rich_message: rich_message }
    body[:reply_markup] = reply_markup if reply_markup
    result('editMessageText', body)
  end

  def literal_payload(text)
    { blocks: [{ type: 'paragraph', text: { type: 'spoiler', text: text } }], skip_entity_detection: true }
  end

  def preview_payload(text)
    { blocks: [{ type: 'paragraph', text: text }], skip_entity_detection: true }
  end

  def send_payload(chat_id, rich, message_thread_id, reply_to_message_id, reply_markup: nil)
    body = { chat_id: chat_id, rich_message: rich }
    body[:message_thread_id] = message_thread_id if message_thread_id
    body[:reply_parameters]  = { message_id: reply_to_message_id } if reply_to_message_id
    body[:reply_markup] = reply_markup if reply_markup

    result('sendRichMessage', body)
  end

  def markdown_payload(markdown)
    md = markdown.to_s
    raise Rejected, "rich markdown too long (#{md.length} > #{MAX_CHARS} chars)" if md.length > MAX_CHARS

    { markdown: md }
  end

  def result(method, body)
    raw = request(method, body)
    parsed =
      begin
        JSON.parse(raw)
      rescue JSON::ParserError
        raise Ambiguous, 'unreadable Telegram response'
      end
    raise Ambiguous, 'unexpected Telegram response' unless parsed.is_a?(Hash) && [true, false].include?(parsed['ok'])
    unless parsed['ok']
      description = parsed['description']
      return true if method == 'editMessageText' && parsed['error_code'] == 400 && description.to_s.match?(/message is not modified/i)
      if method == 'editMessageText' && parsed['error_code'] == 429
        params = parsed['parameters']
        retry_after = Integer(params['retry_after'], exception: false) if params.is_a?(Hash)
        raise RateLimited.new(retry_after)
      end

      if method == 'editMessageText' && parsed['error_code'] == 400 && description.to_s.match?(/message (?:can't|can not|cannot) be edited/i)
        raise Uneditable, "not ok: #{description}"
      end
      if parsed['error_code'] == 400 && description.to_s.match?(/can't parse (?:entities|markdown|rich message)|unsupported start tag|can't find end of the entity/i)
        raise FormattingRejected, "not ok: #{description}"
      end

      raise Rejected, "not ok: #{description}"
    end
    parsed['result']
  end

  # Returns the raw response body string. Telegram replies 400 with a JSON
  # {ok:false,description} body on bad requests, so 4xx isn't a transport error
  # here — send_rich parses the body and checks `ok`. Transport failures are
  # classified: a read timeout AFTER the request was sent is Ambiguous (Telegram
  # may have created the message → no classic fallback); a failure establishing
  # the connection is Rejected (safe to fall back).
  def request(method, body)
    url  = "#{@base_url}/bot#{@token}/#{method}"
    json = body.to_json
    return @http_post.call(url, json) if @http_post

    uri  = URI.parse(url)
    http = connection_for(uri)
    req = Net::HTTP::Post.new(uri.request_uri, 'Content-Type' => 'application/json')
    req.body = json
    http.request(req).body
  rescue Net::ReadTimeout => e
    close
    raise Ambiguous, "read timeout after send: #{e.class}"
  rescue Rejected, Ambiguous
    raise
  rescue => e
    close
    if TaskDeliveryErrors.pre_send_connection_error?(e) || e.is_a?(SocketError)
      raise Rejected, "connection failed before send: #{e.class}"
    end
    # Unknown transport state → conservatively treat as maybe-sent.
    raise Ambiguous, "transport error: #{e.class}: #{e.message}"
  end

  def connection_for(uri)
    return @connection if @connection&.started?

    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl       = uri.scheme == 'https'
    http.open_timeout  = @timeout
    http.write_timeout = @timeout
    http.read_timeout  = @timeout
    http.max_retries   = 0
    http.keep_alive_timeout = @timeout + 2
    @connection = http.start if @persistent
    http
  end
end
