require 'faraday'

# Only for configured services. Search result URLs go through WebSearch::PublicFetch.
module ServiceHttp
  def self.get(url, params: nil, open_timeout: 10, read_timeout: 10)
    client = Faraday.new(request: { open_timeout: open_timeout, read_timeout: read_timeout })
    response = client.get(url, params)
    10.times do
      break unless [301, 302, 303, 307, 308].include?(response.status) && response.headers['location']

      current = response.env.url
      target = URI.join(current, response.headers['location'])
      break unless target.is_a?(URI::HTTP) && !target.userinfo && target.hostname == current.hostname
      break unless target.origin == current.origin || (current.scheme == 'http' && target.scheme == 'https' && target.port == 443)

      response = client.get(target)
    end
    raise Faraday::Error, "HTTP #{response.status}" unless response.success?

    response
  end
end
