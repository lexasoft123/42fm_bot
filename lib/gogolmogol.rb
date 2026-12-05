require 'httparty'
require 'rest-client'
require 'tempfile'
require 'uri'
require 'ipaddr'
require 'timeout'

class Gogolmogol
  SearchError = Class.new(StandardError)
  KeyError = Class.new(SearchError)
  SEARCH_URL = 'https://www.googleapis.com/customsearch/v1'.freeze
  SEARCH_TIMEOUT = 8
  GOOGLE_ERROR_REASONS = %w[
    accessNotConfigured authError backendError badRequest dailyLimitExceeded dailyLimitExceededUnreg
    forbidden invalid invalidParameter keyInvalid notFound quotaExceeded rateLimitExceeded required
    userRateLimitExceeded API_KEY_INVALID API_KEY_SERVICE_BLOCKED PERMISSION_DENIED RESOURCE_EXHAUSTED
    INVALID_ARGUMENT UNAUTHENTICATED INTERNAL UNAVAILABLE
  ].freeze
  EXT_BY_MIME    = { 'image/gif' => 'gif', 'image/png' => 'png', 'image/webp' => 'webp' }.freeze
  DEFAULT_EXT    = 'jpg'
  SCRAPE_HEADERS = {
    'User-Agent' => 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'
  }.freeze

  @@access_rights = Settings.google

  def initialize(query, media_type: 'text')
    @query      = query
    @media_type = media_type
    @access_idx = (0...@@access_rights.count).to_a.shuffle
  end

  def search_results(limit: 3, deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + SEARCH_TIMEOUT)
    @access_idx.each_index do |attempt|
      search = search_attempt(attempt, deadline)
      return search.first(limit).map { |item| { title: item['title'], link: item['link'], snippet: item['snippet'].to_s } }
    rescue KeyError
      # Only authentication and quota failures can be addressed by another key.
    rescue SearchError
      break
    end
    raise SearchError, 'Google Search недоступен: ни один запрос к API не завершился успешно'
  end

  # Caller owns Tempfile lifecycle (close + unlink).
  def download_results(limit: 4)
    search_results(limit: limit).filter_map do |r|
      tmp, mime = download(r[:link])
      { tmp: tmp, mime: mime, link: r[:link] } if tmp
    end
  end

  private

  def search_attempt(number, deadline)
    creds = @@access_rights[@access_idx[number]]
    get_search(number + 1, deadline, key: creds['api_key'], cx: creds['cx_key'], q: @query)
  end

  def get_search(attempt, deadline, **query)
    query['safe'] = 'off'
    case @media_type
    when 'photo'
      query['searchType'] = 'image'
      query['imgSize']    = 'large'
    when 'gif'
      query['searchType'] = 'image'
      query['fileType']   = 'gif'
      query['imgSize']    = 'large'
    end
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    status = nil
    remaining = [deadline - t0, SEARCH_TIMEOUT].min
    raise SearchError if remaining <= 0

    response = Timeout.timeout(remaining) do
      HTTParty.get(SEARCH_URL, query: query, timeout: remaining, follow_redirects: false)
    end
    status = response.code
    payload = response.parsed_response
    error = payload['error'] if payload.is_a?(Hash)
    if status != 200 || error || !payload.is_a?(Hash) || (payload.key?('items') && !payload['items'].is_a?(Array))
      reason = google_error_reason(error) || (status == 200 ? 'invalid_response' : 'unknown')
      log_search_attempt(:warn, attempt, t0, status, "reason=#{reason}")
      raise KeyError if [401, 403, 429].include?(status)
      raise SearchError
    end
    items = Array(payload['items']).grep(Hash)
    log_search_attempt(:debug, attempt, t0, status, "results=#{items.size}")
    items
  rescue SearchError
    raise
  rescue StandardError => e
    log_search_attempt(:warn, attempt, t0, status, "error_class=#{e.class}")
    raise SearchError
  end

  def google_error_reason(error)
    return unless error.is_a?(Hash)

    reasons = Array(error['errors']).grep(Hash).map { |entry| entry['reason'] }
    (reasons + [error['status']]).find { |reason| GOOGLE_ERROR_REASONS.include?(reason) }
  end

  def log_search_attempt(level, attempt, started, status, detail)
    took_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    LOGGER.public_send(level, "#{self.class.name}#get_search media=#{@media_type} attempt=#{attempt} http_status=#{status || 'none'} took=#{took_ms}ms #{detail}")
  end

  # SSRF guard for Google-returned URLs: allow only http(s) + reject literal-IP
  # hosts in loopback/private/link-local ranges. Residual risks not handled
  # here: (1) hostname → private-IP via DNS; (2) public→private redirects
  # (RestClient follows up to max_redirects without re-validating each hop).
  def safe_url?(url)
    uri = URI.parse(url)
    return false unless %w[http https].include?(uri.scheme)
    host = uri.host&.downcase
    return false if host.nil? || host.empty? || host == 'localhost'
    if (ip = (IPAddr.new(host) rescue nil))
      return false if ip.loopback? || ip.private? || ip.link_local?
    end
    true
  rescue URI::InvalidURIError
    false
  end

  def download(url)
    unless safe_url?(url)
      LOGGER.warn "#{self.class.name}#download: blocked unsafe URL: #{url.to_s[0, 80]}"
      return [nil, nil]
    end
    data = RestClient::Request.execute(
      method: :get, url: url, headers: SCRAPE_HEADERS,
      timeout: 10, max_redirects: 3
    )
    mime = data.headers[:content_type]&.split(';')&.first || 'image/jpeg'
    ext  = EXT_BY_MIME.fetch(mime, DEFAULT_EXT)
    tmp  = Tempfile.new(['gsearch_', ".#{ext}"])
    tmp.binmode; tmp.write(data.body); tmp.flush
    [tmp, mime]
  rescue => e
    LOGGER.warn "#{self.class.name}#download: skipping #{url}: #{e.message}"
    [nil, nil]
  end
end
