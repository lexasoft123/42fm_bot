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

  def test_horoscope_xml_and_html
    with_http do |http|
      http.get('/r/export/utf/xml/daily/com.xml') { [200, {}, '<daily><today> ok</today></daily>'] }
      http.get('/horoscope/erotic') do
        [200, {}, '<div class="horoscope-row"><div class="horoscope-block"><div class="ico"><span class="t">Leo</span></div><div class="text">ok</div></div></div>']
      end
      horoscope = Horoscope.new('Sam')
      assert_equal 'Sam ok', horoscope.predict!
      assert_equal 'ok', horoscope.get_sexy('leo')
    end
  end

  def test_redirect_cannot_change_host
    with_http do |http|
      http.get('/start') { [302, { 'Location' => 'https://other.example/private' }, ''] }
      assert_raises(Faraday::Error) { ServiceHttp.get('https://example.org/start') }
    end
  end
end
