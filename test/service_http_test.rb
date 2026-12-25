require_relative 'test_helper'
require_relative '../lib/weather'
require_relative '../lib/command_result'
require_relative '../lib/commands/base'
require_relative '../lib/commands/weather'
require_relative '../lib/radio'
require_relative '../lib/horoscope'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

module Settings
  def self.weather
    { 'api_url' => 'https://weather.example/current', 'api_key' => 'secret' }
  end
end

class ServiceHttpTest < BotTest
  def with_http
    stubs = Faraday::Adapter::Test::Stubs.new
    build = Faraday.method(:new)
    client = ->(**opts) { build.call(**opts) { |f| f.adapter :test, stubs } }
    Faraday.stub(:new, client) { yield stubs }
    stubs.verify_stubbed_calls
  end

  def test_weather_command_formats_a_successful_forecast
    with_http do |http|
      http.get('/current') do
        body = { name: 'London', sys: { country: 'GB' }, weather: [{ description: 'rain' }],
                 main: { temp: 12, temp_min: 10, temp_max: 13 }, wind: { speed: 3 }, clouds: { all: 50 } }
        [200, {}, body.to_json]
      end
      command = Commands::Weather.new(Struct.new(:cmd).new('!погода London'))
      assert command.match?
      assert_match(/London,GB rain.*clouds: 50%\z/m, command.execute.payload)
    end
  end

  def test_weather_parameters_timeouts_and_error_policy
    with_http do |http|
      http.get('/current') do |env|
        assert_equal %w[New,York secret metric], env.params.values_at('q', 'appid', 'units')
        assert_equal [3, 5], [env.request.open_timeout, env.request.read_timeout]
        [401, {}, 'invalid key']
      end
      weather = Weather.new('New York')
      assert_equal 'Не удалось получить прогноз погоды.', weather.search!
      error = assert_raises(Faraday::Error) { weather.search!(raise_errors: true) }
      assert_equal 'HTTP 401', error.message
    end
  end

  def test_radio_follows_relative_redirect_and_sums_listeners
    with_http do |http|
      http.get('/status-json.xsl') { [302, { 'Location' => '/stats' }, ''] }
      http.get('/stats') { [200, {}, '{"icestats":{"source":[{"listeners":3},{"listeners":5}]}}'] }
      assert_equal 8, Radio.new.listeners
    end
  end

  def test_horoscopes_use_separate_newsler_pages
    with_http do |http|
      page = lambda do |forecast|
        [200, {}, <<~HTML]
          <div class="horoscope-row">
            <div class="horoscope-block"></div>
            <div class="horoscope-block">
              <div class="ico"><span class="t"> Лев </span></div>
              <div class="text"> #{forecast} </div>
            </div>
          </div>
        HTML
      end
      http.get('/horoscope') do |env|
        assert_equal 'https://www.newsler.ru/horoscope', env.url.to_s
        page.call('Привет!')
      end
      http.get('/horoscope/erotic') { page.call('Свидание') }
      horoscope = Horoscope.new('Sam')
      assert_equal 'Sam Привет!', horoscope.predict!
      assert_equal 'Свидание', horoscope.get_sexy('лев')
      assert_nil horoscope.get_sexy('рак')
    end
  end

  def test_daily_horoscope_falls_back_on_empty_page_or_http_error
    [200, 503].each do |status|
      with_http do |http|
        http.get('/horoscope') { [status, {}, '<html></html>'] }
        assert_includes Horoscope::FAILS, Horoscope.new('Sam').predict!
      end
    end
  end

  def test_redirect_cannot_change_host
    with_http do |http|
      http.get('/start') { [302, { 'Location' => 'https://other.example/private' }, ''] }
      assert_raises(Faraday::Error) { ServiceHttp.get('https://example.org/start') }
    end
  end
end
