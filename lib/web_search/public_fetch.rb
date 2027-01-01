require 'ipaddr'
require 'net/http'
require 'nokogiri'
require 'socket'
require 'tempfile'
require 'timeout'
require 'uri'
require_relative 'page'

module WebSearch
  # Reads only public HTTP(S) resources. Each connection uses a validated IP
  # address, while TLS and the HTTP Host header use the original hostname.
  class PublicFetch
    MAX_REDIRECTS = 2
    MAX_PAGE_BYTES = 1_048_576
    MAX_IMAGE_BYTES = 8 * 1_048_576
    MAX_PAGE_TEXT_CHARS = 24_000
    TOOL_EXCERPT_CHARS = 15_000
    PAGE_TYPES = %w[text/markdown text/html application/xhtml+xml text/plain].freeze
    IMAGE_EXTENSIONS = {
      'image/jpeg' => '.jpg',
      'image/png' => '.png',
      'image/webp' => '.webp',
      'image/gif' => '.gif'
    }.freeze
    SPECIAL_IPV4 = %w[
      0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
      172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.88.99.0/24 192.168.0.0/16
      198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/3
    ].map { |subnet| IPAddr.new(subnet) }.freeze
    GLOBAL_IPV6 = IPAddr.new('2000::/3').freeze
    SPECIAL_IPV6 = %w[2001::/23 2001:db8::/32 2002::/16 3fff::/20].map { |subnet| IPAddr.new(subnet) }.freeze
    FetchError = Class.new(StandardError)
    NETWORK_ERRORS = [Timeout::Error, SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError,
                      Net::HTTPBadResponse, Net::ProtocolError].freeze

    def self.network_errors
      # Production loads socksify at boot. Standalone callers do not need to
      # install its socket patch just to classify transport failures.
      defined?(::SOCKSError) ? NETWORK_ERRORS + [::SOCKSError] : NETWORK_ERRORS
    end

    def self.public_url?(url)
      !parse_url(url).nil?
    end

    def self.authorized_page(url, sources)
      target = parse_url(url)
      return unless target
      return url if sources.include?(url)

      post = Page.post_id(target)
      target.fragment = nil
      sources.find do |source|
        uri = parse_url(source)
        next false unless uri
        uri.fragment = nil
        (post && post == Page.post_id(uri)) || target.normalize == uri.normalize
      end
    end

    def self.parse_url(url)
      return unless url.is_a?(String) && url.bytesize <= 2_048

      uri = URI.parse(url)
      return unless uri.is_a?(URI::HTTP) && uri.hostname && !uri.userinfo && uri.port == uri.default_port
      host = uri.hostname.downcase.delete_suffix('.')
      return if host.empty? || host == 'localhost' || host.end_with?('.localhost')

      literal = IPAddr.new(host) rescue nil
      uri if !literal || public_ip?(literal)
    rescue URI::InvalidURIError, URI::InvalidComponentError
      nil
    end

    def self.public_ip?(address)
      address = address.native if address.ipv4_mapped?
      if address.ipv4?
        SPECIAL_IPV4.none? { |subnet| subnet.include?(address) }
      else
        GLOBAL_IPV6.include?(address) && SPECIAL_IPV6.none? { |subnet| subnet.include?(address) }
      end
    end

    def initialize(cloudflare: nil)
      @cloudflare = cloudflare
    end

    def page(url, deadline:)
      result = read_page(url, deadline: deadline, limit: MAX_PAGE_TEXT_CHARS)
      result.text if result.status == :ok || result.reason == :size_limit
    end

    def read_page(url, deadline:, limit: TOOL_EXCERPT_CHARS)
      reader = :direct
      hops = 0
      data = fetch(url, deadline: deadline, limit: MAX_PAGE_BYTES, mime_types: PAGE_TYPES) do |uri|
        hops += 1
        next unless (id = Page.post_id(uri))

        # Send only the public status ID. Never forward the original query or chat data.
        reader = :fxtwitter
        body, = fetch("https://api.fxtwitter.com/2/status/#{id}", deadline: deadline,
          limit: MAX_PAGE_BYTES, mime_types: ['application/json']) do |endpoint|
          raise FetchError, 'invalid_redirect' unless endpoint.scheme == 'https' && endpoint.hostname == 'api.fxtwitter.com'
        end
        return Page.post(body, id)
      end
      page = Page.document(*data, limit)
      if hops == 1 && %i[no_readable_text preview_only app_shell].include?(page.reason) &&
         %w[text/html application/xhtml+xml].include?(data[1])
        page = render_page(url, deadline, limit) || page
      end
      page
    rescue FetchError => e
      Page.new(:unavailable, reader, nil, e.message)
    rescue ArgumentError, EncodingError, Nokogiri::XML::SyntaxError
      Page.new(:unavailable, reader, nil, :invalid_document)
    end

    def image(url, deadline:)
      body, mime = fetch(url, deadline: deadline, limit: MAX_IMAGE_BYTES, mime_types: IMAGE_EXTENSIONS.keys)
      return unless body && image_signature?(body, mime)

      file = Tempfile.new(['web_search_', IMAGE_EXTENSIONS.fetch(mime)], binmode: true)
      file.write(body)
      file.flush
      { tmp: file, mime: mime, link: url }
    rescue FetchError, IOError, SystemCallError
      file&.close!
      nil
    end

    private

    # Only the interactive tool opts into third-party rendering. The direct
    # request must already have validated and reached this exact public URL.
    def render_page(url, deadline, limit)
      config = @cloudflare
      return unless config.is_a?(Hash) && config['enabled'] == true
      uri = self.class.parse_url(url)
      hosts = config['allowed_hosts']
      return unless uri.is_a?(URI::HTTPS) && !uri.query && !uri.fragment
      return unless hosts.is_a?(Array) && hosts.include?(uri.hostname.downcase)
      account = config['account_id']
      token = config['api_token']
      return unless account.is_a?(String) && account.size == 32 && account.count('0-9a-fA-F') == 32
      return unless token.is_a?(String) && !token.strip.empty?

      remaining = deadline - monotonic
      return unless remaining.positive?
      Timeout.timeout(remaining) do
        endpoint = URI("https://api.cloudflare.com/client/v4/accounts/#{account}/browser-run/markdown")
        address = resolve_ip(endpoint.hostname)
        return unless address
        post = Net::HTTP::Post.new(endpoint.request_uri)
        post['Authorization'] = "Bearer #{token}"
        post['Content-Type'] = 'application/json'
        post.body = JSON.generate(url: url, gotoOptions: { waitUntil: 'networkidle2', timeout: (remaining * 1000).ceil })
        response = request(endpoint, address, deadline, MAX_PAGE_BYTES, ['application/json'], post)
        return unless response.is_a?(Array)
        payload = JSON.parse(response.first)
        return unless payload.is_a?(Hash) && payload['success'] == true && payload['result'].is_a?(String)
        meta = payload.fetch('meta', {})
        return unless meta.is_a?(Hash) && meta.fetch('status', 200) == 200 && !meta.key?('redirectChain')
        return unless self.class.parse_url(meta.fetch('finalUrl', url))&.normalize == uri.normalize
        text = Page.without_frontmatter(payload['result'])
        Page.bounded(:cloudflare, text, limit) unless text.empty?
      end
    rescue FetchError, JSON::ParserError, ArgumentError, *self.class.network_errors
      nil
    end

    def image_signature?(body, mime)
      case mime
      when 'image/jpeg' then body.start_with?("\xFF\xD8\xFF".b)
      when 'image/png' then body.start_with?("\x89PNG\r\n\x1A\n".b)
      when 'image/webp' then body.start_with?('RIFF') && body.byteslice(8, 4) == 'WEBP'
      when 'image/gif' then body.start_with?('GIF87a', 'GIF89a')
      end
    end

    def fetch(url, deadline:, limit:, mime_types:)
      remaining = deadline - monotonic
      raise FetchError, 'timeout' unless remaining.positive?

      Timeout.timeout(remaining) do
        uri = self.class.parse_url(url)
        (MAX_REDIRECTS + 1).times do
          raise FetchError, 'invalid_url' unless uri
          yield uri if block_given?

          address = resolve_ip(uri.hostname)
          raise FetchError, 'blocked_address' unless address

          response = request(uri, address, deadline, limit, mime_types)
          return response if response.is_a?(Array)
          raise FetchError, 'invalid_redirect' unless response

          uri = self.class.parse_url(URI.join(uri.to_s, response).to_s)
        end
        raise FetchError, 'redirect_limit'
      end
    rescue Timeout::Error
      raise FetchError, 'timeout'
    rescue URI::Error, IPAddr::InvalidAddressError, *self.class.network_errors
      raise FetchError, 'network_error'
    end

    def resolve_ip(host)
      addresses = Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map { |addr| IPAddr.new(addr.ip_address).native }.uniq
      return if addresses.empty? || !addresses.all? { |address| self.class.public_ip?(address) }

      # Use IPv4 when both families resolve. Production SOCKS may be IPv4-only.
      (addresses.find(&:ipv4?) || addresses.first).to_s
    end

    def request(uri, address, deadline, limit, mime_types, request = nil)
      remaining = deadline - monotonic
      raise Timeout::Error unless remaining.positive?

      # An environment proxy could resolve the hostname a second time.
      http = Net::HTTP.new(uri.hostname, uri.port, nil)
      http.ipaddr = address
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = http.write_timeout = [remaining, 3].min
      http.read_timeout = request ? remaining : http.open_timeout
      http.max_retries = 0
      request ||= Net::HTTP::Get.new(uri.request_uri)
      request['Accept'] = mime_types.join(', ')
      request['Accept-Encoding'] = 'identity'
      request['User-Agent'] = '42FM-WebSearch/1.0'
      http.request(request) do |response|
        return response['location'] if response.is_a?(Net::HTTPRedirection)
        raise FetchError, "http_#{response.code}" unless response.is_a?(Net::HTTPOK)

        content_type = response['content-type'].to_s
        mime = content_type.split(';', 2).first.to_s.strip.downcase
        raise FetchError, 'unsupported_content' unless mime_types.include?(mime)
        raise FetchError, 'too_large' if response['content-length'].to_i > limit
        encoding = response['content-encoding']
        raise FetchError, 'unsupported_encoding' if encoding && encoding.downcase != 'identity'

        body = String.new(encoding: Encoding::BINARY)
        response.read_body do |chunk|
          raise FetchError, 'too_large' if body.bytesize + chunk.bytesize > limit

          body << chunk
        end
        raise FetchError, 'incomplete_body' if response['content-length'] && response['content-length'].to_i != body.bytesize
        return [body, mime, response_charset(content_type)]
      end
    end

    def response_charset(content_type)
      name = content_type[/;\s*charset\s*=\s*["']?([\w.-]+)/i, 1]
      Encoding.find(name) if name
    rescue ArgumentError
      nil
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
