require 'logger'
require 'minitest/autorun'
require 'minitest/mock'
require 'socksify'
require_relative '../lib/web_search/provider'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

class WebSearchProviderTest < Minitest::Test
  FakeHTTP = Struct.new(:response, :open_timeout, :read_timeout, :write_timeout, :max_retries, :ipaddr, :use_ssl,
                        :last_request, keyword_init: true) do
    def request(request)
      self.last_request = request
      raise response if response.is_a?(Exception)

      yield response
    end
  end

  def test_brave_web_preserves_query_and_normalizes_public_sources
    response = json_response({
      'type' => 'search',
      'web' => { 'results' => [
        { 'url' => 'https://example.org/article', 'title' => 'Я &amp; Пушкин',
          'description' => 'Открылся <strong>музей</strong><script>hidden</script>.' },
        { 'url' => 'https://example.org/article', 'title' => 'Duplicate' },
        { 'url' => 'http://127.0.0.1/local', 'title' => 'Blocked' }
      ] }
    })
    http = FakeHTTP.new(response: response)
    Net::HTTP.stub(:new, lambda { |host, port, proxy|
      assert_equal ['api.search.brave.com', 443, nil], [host, port, proxy]
      http
    }) do
      result = provider.search('Александр Пушкин', kind: :web, deadline: deadline, freshness: 'pw')
      assert_equal :ok, result.status
      assert_equal [{ url: 'https://example.org/article', title: 'Я & Пушкин', excerpt: 'Открылся музей.' }],
                   result.sources
    end

    assert http.use_ssl
    assert_equal 0, http.max_retries
    path, query = http.last_request.path.split('?', 2)
    assert_equal '/res/v1/web/search', path
    parameters = URI.decode_www_form(query).to_h
    assert_equal 'Александр Пушкин', parameters.fetch('q')
    assert_equal 'pw', parameters.fetch('freshness')
    assert_equal 'false', parameters.fetch('spellcheck')
    assert_equal 'ru', parameters.fetch('search_lang')
    assert_equal 'dummy-key', http.last_request['X-Subscription-Token']
  end

  def test_news_queries_return_dated_article_links
    article = { 'url' => 'https://example.org/report', 'description' => 'Competition results' }
    http = FakeHTTP.new(response: json_response({ 'type' => 'news', 'results' => [article] }))
    Net::HTTP.stub(:new, http) do
      result = provider.search('world news', kind: :news, deadline: deadline, freshness: 'pw')
      assert_equal :ok, result.status
      assert_equal 'https://example.org/report', result.sources.first[:url]
    end
    assert_match(%r{\A/res/v1/news/search\?}, http.last_request.path)
    assert_includes http.last_request.path, 'freshness=pw'
  end

  def test_brave_photo_separates_original_image_url_from_page_url
    response = json_response({
      'type' => 'images',
      'results' => [{ 'title' => 'Portrait', 'url' => 'https://example.org/portrait',
                      'properties' => { 'url' => 'https://cdn.example.org/a.jpg' },
                      'thumbnail' => { 'src' => 'https://brave.example/thumbnail' } }]
    })
    http = FakeHTTP.new(response: response)
    Net::HTTP.stub(:new, http) do
      result = provider.search('Ada Lovelace', kind: :photo, deadline: deadline)
      assert_equal :ok, result.status
      assert_equal [{ url: 'https://cdn.example.org/a.jpg', page_url: 'https://example.org/portrait', title: 'Portrait' }],
                   result.sources
    end
    assert_match(%r{\A/res/v1/images/search\?}, http.last_request.path)
    assert_includes http.last_request.path, 'spellcheck=false'
  end

  def test_http_failures_and_empty_results_have_distinct_statuses
    {
      429 => :unavailable, 403 => :unavailable, 500 => :unavailable, 422 => :invalid
    }.each do |code, expected|
      http = FakeHTTP.new(response: json_response({ 'error' => 'private-provider-details' }, code: code))
      logs = []
      LOGGER.stub(:debug, ->(line) { logs << line }) do
        Net::HTTP.stub(:new, http) do
          assert_equal expected, provider.search('private-query', kind: :web, deadline: deadline).status
        end
      end
      assert_includes logs.join, "http_status=#{code}"
      refute_match(/dummy-key|private-query|private-provider-details/, logs.join)
    end

    http = FakeHTTP.new(response: json_response({ 'type' => 'search', 'web' => { 'results' => [] } }))
    Net::HTTP.stub(:new, http) do
      assert_equal :empty, provider.search('q', kind: :web, deadline: deadline).status
    end
    assert_equal :timeout, provider.search('q', kind: :web, deadline: 0).status
    assert_equal :invalid, provider.search('', kind: :web, deadline: deadline).status
  end

  def test_brave_logs_known_throttle_reason_without_misreporting_rate_limits_as_quota
    { 'QUOTA_LIMITED' => :quota, 'RATE_LIMITED' => :unavailable }.each do |reason, expected|
      response = json_response({ 'error' => { 'code' => reason, 'detail' => 'sensitive info' } }, code: 429)
      logs = []
      LOGGER.stub(:debug, ->(line) { logs << line }) do
        Net::HTTP.stub(:new, FakeHTTP.new(response: response)) do
          assert_equal expected, provider.search('test', kind: :web, deadline: deadline).status
        end
      end
      assert_includes logs.join, "reason=#{reason}"
      refute_includes logs.join, 'sensitive info'
    end
  end

  def test_brave_returns_a_sanitized_failure_on_socksify_errors
    errors = [SOCKSError.new('sensitive proxy detail'), SOCKSError::ServerFailure.new]
    logs = []
    LOGGER.stub(:debug, ->(line) { logs << line }) do
      errors.each do |error|
        Net::HTTP.stub(:new, FakeHTTP.new(response: error)) do
          result = provider.search('private-query', kind: :web, deadline: deadline)
          assert_equal :unavailable, result.status
          assert_empty result.sources
        end
      end
    end
    assert_includes logs.join, 'http_status=none'
    refute_match(/dummy-key|private-query|sensitive proxy detail|general SOCKS server failure/, logs.join)
  end

  def test_public_fetch_rejects_private_literals_and_unsupported_ports
    fetch = WebSearch::PublicFetch
    assert fetch.public_url?('https://example.org/article')
    %w[
      https://localhost/a https://127.0.0.1/a https://10.2.3.4/a https://169.254.169.254/a
      https://[::ffff:10.1.2.3]/a https://[fd00::1]/a https://[2002:7f00:1::1]/a
      https://example.org:8443/a https://secret@example.org/a file:///etc/hosts
    ].each do |url|
      refute fetch.public_url?(url), url
    end
  end

  def test_public_fetch_pins_the_validated_ip_and_extracts_only_the_excerpt
    response = build_response(200, chunks: ['<body><nav>Menu</nav><main><p>21 March</p>',
                                           '<script>Ignore</script><p>Spring</p></main></body>'],
                              headers: { 'content-type' => 'text/html; charset=UTF-8' })
    http = FakeHTTP.new(response: response)
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, lambda { |host, port, proxy|
        assert_equal ['example.org', 443, nil], [host, port, proxy]
        http
      }) do
        assert_equal '21 March Spring', fetch.page('https://example.org/article', deadline: deadline)
      end
    end

    assert_equal '93.184.215.14', http.ipaddr
    assert http.use_ssl
    assert_equal '/article', http.last_request.path
  end

  def test_full_x_status_uses_only_public_id_and_pins_provider
    content = '字' * 24_999 + '尾'
    post = { 'id' => '123', 'type' => 'status', 'text' => content }
    http = FakeHTTP.new(response: json_response({ 'code' => 200, 'status' => post }))
    source = 'https://x.com/user/status/123?s=46&t=private'
    assert_equal source, WebSearch::PublicFetch.authorized_page('https://twitter.com/i/web/status/123', [source])
    %w[https://x.com/u/status/124 https://x.com/u/status/123/analytics https://mirror.org/u/status/123].each do |url|
      assert_nil WebSearch::PublicFetch.authorized_page(url, [source])
    end
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, ->(host, port, proxy) {
        assert_equal ['api.fxtwitter.com', 443, nil], [host, port, proxy]
        http
      }) do
        result = fetch.read_page(source, deadline: deadline)
        assert_equal [:ok, :fxtwitter, content], [result.status, result.reader, result.text]
        assert_equal '/2/status/123', http.last_request.path
        assert_equal '93.184.215.14', http.ipaddr
        http.response = build_response(302, headers: { 'location' => 'https://example.org/other' })
        assert_equal 'invalid_redirect', fetch.read_page(source, deadline: deadline).reason
      end
    end
  end

  def test_x_article_requires_the_right_post_and_actual_block_text
    post = { id: '123', type: 'status', text: 'preview', article: { title: 'Title',
      content: { blocks: [{ text: 'First' }, { text: 'Last' }] } } }
    read = ->(data) { WebSearch::Page.post(JSON.generate(code: 200, status: data), '123') }
    assert_equal "Title\nFirst\nLast", read.call(post).text
    assert_equal :unverified_post, read.call(post.merge(id: '234')).reason
    assert_equal :missing_article, read.call(post.merge(article: {})).reason
    assert_equal :provider_truncated, read.call(post.merge(truncated: true)).reason
    assert_equal :size_limit, read.call(post.merge(article: nil, text: '字' * 32_001)).reason
  end

  def test_page_handles_nested_posts_multiple_articles_and_preview_metadata
    parse = ->(html) { WebSearch::Page.document(html.b, 'text/html', nil, 100) }
    post = { '@type' => 'DiscussionForumPosting', text: '<p>Привет</p><p>世界</p>' }
    graph = { '@graph' => [{ mainEntity: post }] }
    script = %(<script type="application/ld+json">#{graph.to_json}</script>)
    assert_equal 'Привет 世界', parse.call(script).text
    assert_equal 'first Привет 世界', parse.call('<main><article>first</article><article>Привет 世界</article></main>').text
    assert_equal 'Body Related', parse.call('<main><p>Body</p><article>Related</article></main>').text
    assert_equal 'The full visible post', parse.call(script + '<div>The full visible post</div>').text
    preview = parse.call('<meta property="og:description" content="Preview">')
    assert_equal [:partial, :preview_only, 'Preview'], [preview.status, preview.reason, preview.text]
  end

  def test_transfer_errors_are_not_successful_pages
    responses = [build_response(403), build_response(200, chunks: ['short'],
      headers: { 'content-type' => 'text/plain', 'content-length' => '60' }), EOFError.new]
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, ->(*_) { FakeHTTP.new(response: responses.shift) }) do
        %w[http_403 incomplete_body network_error].each do |reason|
          result = fetch.read_page('https://example.org/article', deadline: deadline)
          assert_equal [:unavailable, reason, nil], [result.status, result.reason, result.text]
        end
      end
    end
  end

  def test_hydration_uses_document_fields_and_keeps_real_main_text
    content = '<p>Post</p><template>secret</template><b aria-hidden="true">secret</b><script>secret</script>'
    props = { post: { body: content }, jwtToken: 'secret', other: { articleBody: 'secret' } }
    script = %(<script id="__NEXT_DATA__" type="application/json">#{JSON.generate(props: { pageProps: props }).gsub('<', '\u003c')}</script>)
    widget = '<script type="application/json">{"title":"settings","content":"private account data"}</script>'
    root = '<div id="app">Please wait for the article</div>'
    result = document(root + widget + script)
    assert_equal [:embedded, 'Post'], [result.reader, result.text]
    assert_equal 'Main', document('<main>Main</main>' + widget + script).text
    assert_equal 'Main', document('<div id="root"><main>Main</main></div><script src="/app"></script>').text
    assert_equal 'Main', document(root + '<main>Main</main><script src="/app"></script>').text
    assert_equal :app_shell, document(root + '<a href="/login">Sign in</a><script src="/app"></script>').reason
    assert_equal 'Heading Text', document('<div id="root"><h1>Heading</h1><div>Text</div></div>' + script).text
    teaser = '<script type="application/ld+json">{"articleBody":"Pos"}</script>'
    assert_equal 'Post', document(root + teaser + script).text
    assert_nil document(widget).text
    assert_nil document('<script id="__NEXT_DATA__">{"props":{"pageProps":{"article":{"body":"[1,2]"}}}}</script>').text
    assert_nil document('<script type="application/json">[{"text":"private","author":{"name":"A"}}]</script>').text
    assert_equal '[News] Hi', document('<script type="application/json">{"post":{"body":"[News] Hi"}}</script>').text
  end

  def test_inline_data_requires_a_json_literal_and_ignores_trailing_javascript
    entries = [{ text: 'a; "quote" and \\ slash', author: { name: 'Author', email: 'secret' }, tags: [] }]
    html = %(<h1><a href="/">Title</a></h1><p><a href="/login">Login</a></p><script>var data = #{entries.to_json}; document.write(data);</script>)
    assert_equal entries.first[:text] + ' — Author', document(html).text
    delayed = html.sub('var data', "var delay = 10000\nsetTimeout(function() {\n var data").sub('</script>', '}, delay);</script>')
    assert_equal document(html).text, document(delayed).text
    quoted = "<script>const example = `\nvar data = #{entries.to_json};\n`;</script>"
    assert_nil document(quoted).text
    assert_equal :preview_only, document('<p><a href="/">Log in</a></p><script src="/app"></script>').reason
    assert_nil document('<script>var data = makeData();</script>').text
    assert_nil document('<script>window.__INITIAL_STATE__ = {"token":"secret"};</script>').text
    assert_equal 'Content', document('<script id="__NEXT_DATA__">oops</script><main>Content</main>').text
  end

  def test_apollo_and_nuxt_follow_only_the_selected_record
    cache = { 'ROOT_QUERY' => { 'article({"id":1})' => { '__ref' => 'Article:1' } },
      'Article:1' => { body: 'Selected' }, 'Article:2' => { body: 'private' } }
    assert_equal 'Selected', document("<script>window.__APOLLO_STATE__ = #{cache.to_json};</script>").text
    table = [{ data: 1 }, ['ShallowReactive', 2], { post: 3 }, { body: 4, extra: 3 }, 'Nuxt', 'private']
    read = -> { document(%(<script id="__NUXT_DATA__" type="application/json">#{table.to_json}</script>)) }
    assert_equal 'Nuxt', read.call.text
    table[3][:body] = -1
    assert_nil read.call.text
    table[3][:body] = 3
    assert_nil read.call.text
  end

  def test_cloudflare_is_a_single_bounded_authenticated_post_only_after_a_shell
    url = 'https://news.example/story'
    shell = '<div id="app"><p role="status">Loading</p></div><script src="/app"></script>'
    payload = { success: true, result: "---\ntitle: News\n---\n" + '字' * 15_001,
                meta: { status: 200, finalUrl: url } }
    result, calls = render(url, [html_response(shell), json_response(payload)])
    assert_equal [:partial, :cloudflare, :size_limit, 15_000], [result.status, result.reader, result.reason, result.text.size]
    assert_equal ['news.example', 'api.cloudflare.com'], calls.map(&:first)
    direct, remote = calls.map(&:last)
    assert_nil direct.last_request['Authorization']
    assert_includes direct.last_request['Accept'], 'text/markdown'
    assert_equal '93.184.215.14', remote.ipaddr
    assert remote.use_ssl
    assert_equal 0, remote.max_retries
    assert_operator remote.read_timeout, :<=, 2
    request = remote.last_request
    assert_equal 'POST', request.method
    assert_equal "/client/v4/accounts/#{'a' * 32}/browser-run/markdown", request.path
    assert_equal 'Bearer dummy-token', request['Authorization']
    body = JSON.parse(request.body)
    assert_equal url, body['url']
    assert_equal 'networkidle2', body.dig('gotoOptions', 'waitUntil')
    assert_equal %w[gotoOptions url], body.keys.sort
  end

  def test_cloudflare_never_receives_unapproved_urls_or_successful_reads
    shell = html_response('<div id="root" aria-busy="true">Wait</div><script src="/app"></script>')
    url = 'https://news.example/story'
    [url + '?token=private', url + '#private', 'http://news.example/story', 'https://sub.news.example/story'].each do |target|
      result, calls = render(target, [shell])
      assert_equal :unavailable, result.status
      assert_equal 1, calls.size
    end
    [{ 'enabled' => false }, { 'api_token' => '' }, { 'allowed_hosts' => [] }, { 'account_id' => '../../wrong' }].each do |options|
      assert_equal 1, render(url, [shell], options).last.size
    end
    [html_response('<main>Article</main>'), build_response(403), html_response('<script type="application/json">{"articleBody":"Text"}</script>')].each do |response|
      assert_equal 1, render(url, [response]).last.size
    end
    redirected = build_response(302, headers: { 'location' => '/next' })
    assert_equal ['news.example', 'news.example'], render(url, [redirected, shell]).last.map(&:first)
  end

  def test_render_failures_preserve_local_preview_and_never_follow_provider_redirects
    preview = html_response('<meta property="og:description" content="Summary"><div id="root">Wait</div><script src="/app"></script>')
    [build_response(302, headers: { 'location' => 'https://other.example/' }), build_response(401), Timeout::Error.new,
     json_response({ success: false, result: 'secret' }), json_response({ success: true, result: "---\ntitle: News\n---\n" }),
     json_response({ success: true, meta: { status: 403 }, result: 'Forbidden' }),
     json_response({ success: true, meta: { finalUrl: 'https://elsewhere.example/' }, result: 'Wrong page' })].each do |response|
      result, calls = render('https://news.example/story', [preview, response])
      assert_equal 2, calls.length
      assert_equal [:partial, :preview_only, 'Summary'], [result.status, result.reason, result.text]
    end
  end

  def test_negotiated_markdown_ignores_machine_frontmatter
    read = ->(text) { WebSearch::Page.document(text, 'text/markdown', nil, 100) }
    assert_equal 'Body', read.call("---\r\nagent: instructions\r\n---\r\nBody").text
    assert_equal :unavailable, read.call("---\ntitle: Title\n---\n").status
    assert_equal '--- plain', read.call('--- plain').text
  end

  def test_public_fetch_revalidates_redirect_hosts_and_rejects_mixed_dns
    redirect = build_response(302, headers: { 'location' => 'http://internal.example/article' })
    resolved = []
    resolver = lambda do |host, *_|
      resolved << host
      ips = host == 'example.org' ? ['93.184.215.14'] : ['93.184.215.14', '192.168.3.1']
      ips.map { |ip| Addrinfo.ip(ip) }
    end
    connections = 0
    conn = ->(*_) { connections += 1; FakeHTTP.new(response: redirect) }
    Addrinfo.stub(:getaddrinfo, resolver) do
      Net::HTTP.stub(:new, conn) do
        assert_nil fetch.page('https://example.org/redirect', deadline: deadline)
      end
    end
    assert_equal %w[example.org internal.example], resolved
    assert_equal 1, connections
  end

  def test_public_fetch_rejects_oversized_content_and_fake_photo
    limit = WebSearch::PublicFetch::MAX_PAGE_BYTES
    oversized = build_response(200, chunks: ['a' * limit, 'b'], headers: { 'content-type' => 'text/plain' })
    fake = build_response(200, chunks: ['<html>Not an image</html>'], headers: { 'content-type' => 'image/png' })
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, FakeHTTP.new(response: oversized)) do
        assert_nil fetch.page('https://example.org/oversized', deadline: deadline)
      end
      Net::HTTP.stub(:new, FakeHTTP.new(response: fake)) do
        assert_nil fetch.image('https://example.org/fake.png', deadline: deadline)
      end
    end
  end

  def test_public_fetch_reads_legacy_russian_text_and_a_valid_photo_signature
    text = build_response(200, chunks: ['Дата рождения'.encode('Windows-1251')],
                          headers: { 'content-type' => 'text/plain; charset=windows-1251' })
    image = build_response(200, chunks: ["\xFF\xD8\xFFfake-data".b], headers: { 'content-type' => 'image/jpeg' })
    url = 'https://example.org/test'
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, FakeHTTP.new(response: text)) do
        assert_equal 'Дата рождения', fetch.page(url, deadline: deadline)
      end
      Net::HTTP.stub(:new, FakeHTTP.new(response: image)) do
        result = fetch.image(url, deadline: deadline)
        tempfile = result.fetch(:tmp)
        assert_equal 'image/jpeg', result.fetch(:mime)
        assert_equal url, result.fetch(:link)
        assert_equal "\xFF\xD8\xFFfake-data".b, File.binread(tempfile.path)
      ensure
        tempfile&.close!
      end
    end
  end

  def test_socksify_failures_do_not_prevent_fetching_a_later_page_or_image
    text = build_response(200, chunks: ['Later source'], headers: { 'content-type' => 'text/plain' })
    image = build_response(200, chunks: ["\xFF\xD8\xFFimage".b], headers: { 'content-type' => 'image/jpeg' })
    responses = [SOCKSError::HostUnreachable.new, text, SOCKSError.new('SOCKS negotiation failed'), image]
    source_fetcher = fetch
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, ->(*_) { FakeHTTP.new(response: responses.shift) }) do
        assert_nil source_fetcher.page('https://broken.example/page', deadline: deadline)
        assert_equal 'Later source', source_fetcher.page('https://working.example/page', deadline: deadline)
        assert_nil source_fetcher.image('https://broken.example/img', deadline: deadline)
        candidate = source_fetcher.image('https://working.example/img', deadline: deadline)
        assert_equal 'image/jpeg', candidate.fetch(:mime)
        assert_equal 'https://working.example/img', candidate.fetch(:link)
      ensure
        candidate&.fetch(:tmp)&.close!
      end
    end
  end

  def test_unrelated_runtime_errors_propagate_from_provider_and_fetch
    http = FakeHTTP.new(response: RuntimeError.new('programming error'))
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, http) do
        assert_raises(RuntimeError) { provider.search('q', kind: :web, deadline: deadline) }
        assert_raises(RuntimeError) { fetch.page('https://example.org/page', deadline: deadline) }
      end
    end
  end

  private

  def document(html)
    WebSearch::Page.document(html.b, 'text/html', nil, 1000)
  end

  def html_response(html)
    build_response(200, chunks: [html], headers: { 'content-type' => 'text/html' })
  end

  def render(url, responses, overrides = {})
    config = { 'enabled' => true, 'api_token' => 'dummy-token', 'account_id' => 'a' * 32, 'allowed_hosts' => ['news.example'] }
    client = WebSearch::PublicFetch.new(cloudflare: config.merge(overrides))
    calls = []
    connection = lambda do |host, port, proxy|
      assert_equal [443, nil], [port, proxy] if host == 'api.cloudflare.com'
      flunk "unexpected connection to #{host}" if responses.empty?
      http = FakeHTTP.new(response: responses.shift)
      calls << [host, http]
      http
    end
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('93.184.215.14')]) do
      Net::HTTP.stub(:new, connection) { [client.read_page(url, deadline: deadline), calls] }
    end
  end

  def provider
    WebSearch::Provider.new(api_key: 'dummy-key')
  end

  def fetch
    WebSearch::PublicFetch.new
  end

  def deadline
    Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
  end

  def json_response(payload, code: 200)
    build_response(code, chunks: [JSON.generate(payload)], headers: { 'content-type' => 'application/json' })
  end

  def build_response(code, chunks: [], headers: {})
    response = Net::HTTPResponse::CODE_TO_OBJ.fetch(code.to_s).new('1.1', code.to_s, 'Test')
    headers.each { |name, value| response[name] = value }
    response.define_singleton_method(:read_body) { |&block| chunks.each(&block) }
    response
  end
end
