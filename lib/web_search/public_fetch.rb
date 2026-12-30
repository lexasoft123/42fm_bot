require 'ipaddr'
require 'net/http'
require 'nokogiri'
require 'socket'
require 'tempfile'
require 'timeout'
require 'uri'

module WebSearch
  # Reads only public HTTP(S) resources. Each connection uses a validated IP
  # address, while TLS and the HTTP Host header use the original hostname.
  class PublicFetch
    MAX_REDIRECTS = 2
    MAX_PAGE_BYTES = 1_048_576
    MAX_IMAGE_BYTES = 8 * 1_048_576
    MAX_PAGE_TEXT_CHARS = 24_000
    TOOL_EXCERPT_CHARS = 15_000
    PAGE_TYPES = %w[text/html application/xhtml+xml text/plain].freeze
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

    def page(url, deadline:)
      body, mime, charset = fetch(url, deadline: deadline, limit: MAX_PAGE_BYTES, mime_types: PAGE_TYPES)
      return unless body

      text = if mime == 'text/plain'
        body.force_encoding(charset || Encoding::UTF_8).encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
      else
        document = Nokogiri::HTML(body, nil, charset&.name, Nokogiri::XML::ParseOptions::DEFAULT_HTML |
          Nokogiri::XML::ParseOptions::NONET)
        document.css('script, style, nav, header, footer, aside, noscript, template, [hidden]').remove
        scope = document.at_css('main, article') || document.at_css('body')
        scope&.xpath('.//text()')&.map(&:text)&.join(' ')
      end
      text = text.to_s.gsub(/[[:space:]]+/, ' ').strip
      return if text.empty?
      return text if text.length <= MAX_PAGE_TEXT_CHARS

      prefix = text.slice(0, MAX_PAGE_TEXT_CHARS).rpartition(' ').first
      prefix unless prefix.empty?
    rescue ArgumentError, EncodingError, Nokogiri::XML::SyntaxError
      nil
    end

    def image(url, deadline:)
      body, mime = fetch(url, deadline: deadline, limit: MAX_IMAGE_BYTES, mime_types: IMAGE_EXTENSIONS.keys)
      return unless body && image_signature?(body, mime)

      file = Tempfile.new(['web_search_', IMAGE_EXTENSIONS.fetch(mime)], binmode: true)
      file.write(body)
      file.flush
      { tmp: file, mime: mime, link: url }
    rescue IOError, SystemCallError
      file&.close!
      nil
    end

    private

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
      return unless remaining.positive?

      Timeout.timeout(remaining) do
        uri = self.class.parse_url(url)
        (MAX_REDIRECTS + 1).times do
          return unless uri

          address = resolve_ip(uri.hostname)
          return unless address

          response = request(uri, address, deadline, limit, mime_types)
          return response if response.is_a?(Array)
          return unless response

          uri = self.class.parse_url(URI.join(uri.to_s, response).to_s)
        end
        nil
      end
    rescue FetchError, URI::Error, IPAddr::InvalidAddressError, *self.class.network_errors
      nil
    end

    def resolve_ip(host)
      addresses = Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map { |addr| IPAddr.new(addr.ip_address).native }.uniq
      return if addresses.empty? || !addresses.all? { |address| self.class.public_ip?(address) }

      # Use IPv4 when both families resolve. Production SOCKS may be IPv4-only.
      (addresses.find(&:ipv4?) || addresses.first).to_s
    end

    def request(uri, address, deadline, limit, mime_types)
      remaining = deadline - monotonic
      raise Timeout::Error unless remaining.positive?

      # An environment proxy could resolve the hostname a second time.
      http = Net::HTTP.new(uri.hostname, uri.port, nil)
      http.ipaddr = address
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = http.read_timeout = http.write_timeout = [remaining, 3].min
      http.max_retries = 0
      request = Net::HTTP::Get.new(uri.request_uri, {
        'Accept' => mime_types.join(', '), 'Accept-Encoding' => 'identity', 'User-Agent' => '42FM-WebSearch/1.0'
      })
      http.request(request) do |response|
        return response['location'] if response.is_a?(Net::HTTPRedirection)
        return unless response.is_a?(Net::HTTPOK)

        content_type = response['content-type'].to_s
        mime = content_type.split(';', 2).first.to_s.strip.downcase
        return unless mime_types.include?(mime)
        return if response['content-length'].to_i > limit
        encoding = response['content-encoding']
        return if encoding && encoding.downcase != 'identity'

        body = String.new(encoding: Encoding::BINARY)
        response.read_body do |chunk|
          raise FetchError if body.bytesize + chunk.bytesize > limit

          body << chunk
        end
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
