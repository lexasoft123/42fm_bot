require_relative 'test_helper'
require 'ostruct'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

unless Settings.respond_to?(:google)
  Settings.singleton_class.send(:define_method, :google) {
    [{ 'api_key' => 'k1', 'cx_key' => 'c1' }]
  }
end

require_relative '../lib/gogolmogol'

class GogolmogolTest < BotTest
  def google_response(items: [], status: 200, error: nil)
    payload = error ? { 'error' => error } : { 'items' => items }
    OpenStruct.new(code: status, parsed_response: payload)
  end

  def with_captured_opts
    captured = nil
    get = ->(url, **options) do
      assert_equal Gogolmogol::SEARCH_URL, url
      captured = { query: options[:query][:q], opts: options[:query] }
      google_response
    end
    HTTParty.stub(:get, get) { yield }
    captured
  end

  def test_api_logs_http_status_and_reason_before_rotating_to_a_working_key
    attempted = []
    logged = []
    instance = Gogolmogol.new('private search')
    instance.instance_variable_set(:@access_idx, [0, 0])
    responses = [
      google_response(status: 403, error: {
        'errors' => [{ 'reason' => 'dailyLimitExceeded' }],
        'message' => 'raw upstream message with secret=key-123'
      }),
      google_response(items: [{ 'title' => 'Result', 'link' => 'https://example.com' }])
    ]
    LOGGER.stub(:warn, ->(message) { logged << message }) do
      HTTParty.stub(:get, ->(_url, **options) {
        attempted << options
        responses.shift
      }) do
        assert_equal [{ title: 'Result', link: 'https://example.com', snippet: '' }], instance.search_results
      end
    end

    assert_equal 2, attempted.size
    assert_operator attempted.first[:timeout], :<=, Gogolmogol::SEARCH_TIMEOUT
    assert_operator attempted.last[:timeout], :<=, attempted.first[:timeout]
    assert_match(/media=text attempt=1 http_status=403 took=\d+ms reason=dailyLimitExceeded/, logged.fetch(0))
    refute_match(/key-123|private search/, logged.join)
  end

  def test_all_api_errors_are_distinct_from_a_successful_empty_search
    instance = Gogolmogol.new('test')
    instance.instance_variable_set(:@access_idx, [0])
    logger = []
    response = OpenStruct.new(code: 502, parsed_response: 'Bad Gateway, sensitive response body')
    LOGGER.stub(:warn, ->(message) { logger << message }) do
      HTTParty.stub(:get, response) do
        error = assert_raises(Gogolmogol::SearchError) { instance.search_results }
        refute_includes error.message, 'sensitive response body'
      end
    end
    assert_match(/http_status=502.+reason=unknown/, logger.fetch(0))
    refute_includes logger.join, 'sensitive response body'
    HTTParty.stub(:get, google_response) { assert_empty instance.search_results }
  end

  def test_backend_outage_does_not_repeat_the_request_on_all_keys
    instance = Gogolmogol.new('test')
    instance.instance_variable_set(:@access_idx, [0, 0, 0])
    attempted = 0
    upstream = ->(*) { attempted += 1; google_response(status: 503) }
    HTTParty.stub(:get, upstream) { assert_raises(Gogolmogol::SearchError) { instance.search_results } }
    assert_equal 1, attempted
  end

  def test_media_type_photo_sets_searchType_image_no_fileType
    captured = with_captured_opts do
      Gogolmogol.new('cat', media_type: 'photo').search_results(limit: 1)
    end
    assert_equal 'image', captured[:opts]['searchType']
    assert_equal 'large', captured[:opts]['imgSize']
    assert_nil captured[:opts]['fileType']
  end

  def test_media_type_gif_sets_fileType_gif_and_no_query_rewrite
    captured = with_captured_opts do
      Gogolmogol.new('найди гиф котика', media_type: 'gif').search_results(limit: 1)
    end
    assert_equal 'image', captured[:opts]['searchType']
    assert_equal 'gif',   captured[:opts]['fileType']
    assert_equal 'large', captured[:opts]['imgSize']
    assert_equal 'найди гиф котика', captured[:query],
                 'query must reach gem verbatim — the гиф→gif animated gsub was removed'
  end

  def test_media_type_text_sets_no_image_opts
    captured = with_captured_opts do
      Gogolmogol.new('news today', media_type: 'text').search_results(limit: 1)
    end
    refute captured[:opts].key?('searchType'), 'text search must not set searchType'
    refute captured[:opts].key?('fileType'),   'text search must not set fileType'
    refute captured[:opts].key?('imgSize'),    'text search must not set imgSize'
  end

  def test_safe_search_is_disabled_for_all_media_types
    %w[text photo gif].each do |mt|
      captured = with_captured_opts do
        Gogolmogol.new('q', media_type: mt).search_results(limit: 1)
      end
      assert_equal 'off', captured[:opts]['safe'], "safe=off must be set for media_type=#{mt}"
    end
  end

  def test_download_results_returns_tempfiles_for_successful_links
    items = [
      { 'title' => 'a', 'link' => 'http://example.com/a.jpg', 'snippet' => '' },
      { 'title' => 'b', 'link' => 'http://example.com/b.jpg', 'snippet' => '' },
      { 'title' => 'c', 'link' => 'http://example.com/c.jpg', 'snippet' => '' }
    ]
    RestClient::Request.singleton_class.send(:alias_method, :__execute, :execute)
    RestClient::Request.singleton_class.send(:define_method, :execute) { |_opts|
      OpenStruct.new(headers: { content_type: 'image/jpeg' }, body: 'FAKE_JPEG_BYTES')
    }

    results = HTTParty.stub(:get, google_response(items: items)) { Gogolmogol.new('cat', media_type: 'photo').download_results(limit: 3) }

    assert_equal 3, results.size
    results.each do |r|
      assert_kind_of Tempfile, r[:tmp]
      assert_equal 'image/jpeg', r[:mime]
      assert_match %r{example\.com/[abc]\.jpg}, r[:link]
      assert File.exist?(r[:tmp].path)
      r[:tmp].close; r[:tmp].unlink
    end
  ensure
    RestClient::Request.singleton_class.send(:alias_method, :execute, :__execute)
    RestClient::Request.singleton_class.send(:remove_method, :__execute)
  end

  # Pre-fetch SSRF guard: blocked URLs are dropped before RestClient ever fires.
  # Recorded fetches must be empty for every blocked scheme/host.
  def test_download_results_blocks_unsafe_schemes_and_private_hosts
    items = [
      { 'title' => 'ok',          'link' => 'https://example.com/ok.jpg',                'snippet' => '' },
      { 'title' => 'file',        'link' => 'file:///etc/passwd',                        'snippet' => '' },
      { 'title' => 'localhost',   'link' => 'http://localhost/admin',                    'snippet' => '' },
      { 'title' => 'loopback',    'link' => 'http://127.0.0.1/x.jpg',                    'snippet' => '' },
      { 'title' => 'private',     'link' => 'http://10.0.0.5/x.jpg',                     'snippet' => '' },
      { 'title' => 'linklocal',   'link' => 'http://169.254.169.254/latest/meta-data',   'snippet' => '' }
    ]
    fetched_urls = []
    RestClient::Request.singleton_class.send(:alias_method, :__execute, :execute)
    RestClient::Request.singleton_class.send(:define_method, :execute) { |opts|
      fetched_urls << opts[:url]
      OpenStruct.new(headers: { content_type: 'image/jpeg' }, body: 'OK')
    }

    results = HTTParty.stub(:get, google_response(items: items)) { Gogolmogol.new('cat', media_type: 'photo').download_results(limit: 6) }

    assert_equal ['https://example.com/ok.jpg'], fetched_urls,
                 'only the public https URL must reach RestClient'
    assert_equal 1, results.size
    results.each { |r| r[:tmp].close; r[:tmp].unlink }
  ensure
    RestClient::Request.singleton_class.send(:alias_method, :execute, :__execute)
    RestClient::Request.singleton_class.send(:remove_method, :__execute)
  end

  def test_download_results_drops_failed_links
    items = [
      { 'title' => 'ok',    'link' => 'http://example.com/ok.jpg',    'snippet' => '' },
      { 'title' => 'fail',  'link' => 'http://example.com/fail.jpg',  'snippet' => '' },
      { 'title' => 'ok2',   'link' => 'http://example.com/ok2.jpg',   'snippet' => '' }
    ]
    RestClient::Request.singleton_class.send(:alias_method, :__execute, :execute)
    RestClient::Request.singleton_class.send(:define_method, :execute) { |opts|
      raise 'boom 403' if opts[:url] == 'http://example.com/fail.jpg'
      OpenStruct.new(headers: { content_type: 'image/jpeg' }, body: 'OK')
    }

    results = HTTParty.stub(:get, google_response(items: items)) { Gogolmogol.new('cat', media_type: 'photo').download_results(limit: 3) }
    assert_equal 2, results.size, 'failed link must be filtered out'
    refute results.any? { |r| r[:link] == 'http://example.com/fail.jpg' }
    results.each { |r| r[:tmp].close; r[:tmp].unlink }
  ensure
    RestClient::Request.singleton_class.send(:alias_method, :execute, :__execute)
    RestClient::Request.singleton_class.send(:remove_method, :__execute)
  end
end
