require 'rest_client'
require 'json'
class Weather

  def initialize cmd
    @api_url = Settings.weather["api_url"]
    @app_id  = Settings.weather["api_key"]

    @cmd = cmd.split(/\s/).join(",")
  end

  def search!(raise_errors: false)
    response = RestClient::Request.execute(method: :get, url: @api_url, open_timeout: 3, read_timeout: 5,
                                           headers: { params: { q: @cmd, appid: @app_id, units: 'metric' } })
    LOGGER.debug "#{self.class.name}#search!: code=#{response.code}"
    generate_answer JSON.parse(response.body)
  rescue => e
    LOGGER.error "#{self.class.name}#search!: #{e.message}"
    raise if raise_errors
    "Не удалось получить прогноз погоды."
  end

  def generate_answer response
    if response["count"]
      msg = response["list"].map{|item| city_weather(item)}.join("\n")
    else
      msg = city_weather response
    end
  end

  def city_weather item
    template = "%{city},%{country} %{weather}\n%{temp}°C temperature from %{temp_min} to %{temp_max}°С\nwind: %{speed}m/s, clouds: %{clouds}%"
    template % {
      city: item['name'], country: item["sys"]["country"],
      weather: item["weather"].first["description"],
      temp: item["main"]["temp"],
      temp_min: item["main"]["temp_min"],
      temp_max: item["main"]["temp_max"],
      speed: item["wind"]["speed"],
      clouds: item["clouds"]["all"]
    }
  end
end
