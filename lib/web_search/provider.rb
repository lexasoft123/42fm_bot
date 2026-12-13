require 'json'
require_relative 'public_fetch'

module WebSearch
  class Provider
    HOST = 'api.search.brave.com'.freeze
    MAX_BODY_BYTES = 1_048_576
    MAX_SECONDS = 6
    WEB_LIMIT = 4
    PHOTO_LIMIT = 6
    THROTTLE_REASONS = %w[QUOTA_LIMITED RATE_LIMITED].freeze
    ResponseTooLarge = Class.new(StandardError)
    Result = Struct.new(:status, :sources, keyword_init: true)

    def initialize(api_key:)
      @api_key = api_key.to_s.strip
    end

    def search(query, kind:, deadline:, freshness: nil)
      started = monotonic
      code = nil
      reason = nil
      limit = [deadline - started, MAX_SECONDS].min
      return result(:timeout) unless limit.positive?
      return result(:unavailable) if @api_key.empty?
      return result(:invalid) unless %i[web photo].include?(kind) && valid_query?(query, kind)

      query = query.strip
      Timeout.timeout(limit) do
        code, body = request(query, kind, limit, freshness)
        if code == 200
          sources = normalize(JSON.parse(body), kind)
          result(sources.empty? ? :empty : :ok, sources)
        else
          reason = throttle_reason(body) if code == 429
          result(error_status(code, reason))
        end
      end
    rescue Timeout::Error
      result(:timeout)
    rescue JSON::ParserError, EncodingError, ResponseTooLarge
      result(:invalid)
    rescue *PublicFetch.network_errors
      result(:unavailable)
    ensure
      if defined?(LOGGER)
        elapsed = ((monotonic - started) * 1_000).round
        detail = reason ? " reason=#{reason}" : ''
        LOGGER.debug "WebSearch::Provider kind=#{kind == :photo ? 'photo' : 'web'} http_status=#{code || 'none'} took=#{elapsed}ms#{detail}"
      end
    end

    private

    def valid_query?(query, kind)
      return false unless query.is_a?(String) && query.valid_encoding?

      chars, words = kind == :photo ? [400, 50] : [600, 75]
      query.length <= chars && !query.strip.empty? && query.split.size <= words
    end

    def request(query, kind, limit, freshness)
      params = {
        q: query, country: 'ALL', search_lang: query.match?(/\p{Cyrillic}/) ? 'ru' : 'en',
        count: kind == :photo ? PHOTO_LIMIT : WEB_LIMIT, spellcheck: false, safesearch: 'off'
      }
      params.merge!(result_filter: 'web', text_decorations: false) if kind == :web
      if kind == :web && %w[pd pw pm py].include?(freshness)
        params.merge!(freshness: freshness, result_filter: 'news,web')
      end
      path = "/res/v1/#{kind == :photo ? 'images' : 'web'}/search?#{URI.encode_www_form(params)}"
      request = Net::HTTP::Get.new(path, {
        'X-Subscription-Token' => @api_key, 'Accept' => 'application/json', 'Accept-Encoding' => 'identity'
      })
      http = Net::HTTP.new(HOST, 443, nil)
      http.use_ssl = true
      http.open_timeout = http.read_timeout = http.write_timeout = limit
      http.max_retries = 0
      http.request(request) do |response|
        code = response.code.to_i
        return [code, nil] unless [200, 429].include?(code)
        raise ResponseTooLarge if response['content-length'].to_i > MAX_BODY_BYTES

        body = String.new(encoding: Encoding::BINARY)
        response.read_body do |chunk|
          raise ResponseTooLarge if body.bytesize + chunk.bytesize > MAX_BODY_BYTES

          body << chunk
        end
        return [code, body]
      end
    end

    def normalize(payload, kind)
      unless payload.is_a?(Hash) && payload['type'] == (kind == :photo ? 'images' : 'search')
        raise JSON::ParserError, 'Unexpected Brave response'
      end

      group = payload['web']
      rows = if kind == :photo
        payload['results']
      elsif group.nil?
        []
      elsif group.is_a?(Hash)
        group['results']
      end
      raise JSON::ParserError, 'Invalid Brave search results' unless rows.is_a?(Array)

      news = payload.dig('news', 'results') if kind == :web && payload['news'].is_a?(Hash)
      rows = news + rows if news.is_a?(Array)
      rows.grep(Hash).filter_map do |row|
        if kind == :photo
          url = row['properties']['url'] if row['properties'].is_a?(Hash)
          next unless PublicFetch.public_url?(url)

          page_url = row['url'] if PublicFetch.public_url?(row['url'])
          { url: url, page_url: page_url, title: plain_text(row['title'], 160) }
        else
          next unless PublicFetch.public_url?(row['url'])

          { url: row['url'], title: plain_text(row['title'], 160), excerpt: plain_text(row['description'], 650) }
        end
      end.uniq { |source| source[:url] }.first(kind == :photo ? PHOTO_LIMIT : WEB_LIMIT)
    end

    def plain_text(value, limit)
      fragment = Nokogiri::HTML.fragment(value.to_s)
      fragment.css('script, style').remove
      fragment.text.gsub(/[[:space:]]+/, ' ').strip[0, limit]
    end

    def throttle_reason(body)
      payload = JSON.parse(body)
      reason = payload.dig('error', 'code') if payload.is_a?(Hash) && payload['error'].is_a?(Hash)
      reason if THROTTLE_REASONS.include?(reason)
    rescue JSON::ParserError
      nil
    end

    def error_status(code, reason)
      return :quota if reason == 'QUOTA_LIMITED'
      return :invalid if [400, 422].include?(code)

      :unavailable
    end

    def result(status, sources = [])
      Result.new(status: status, sources: sources)
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
