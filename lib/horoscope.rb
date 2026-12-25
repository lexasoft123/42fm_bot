require 'nokogiri'
require_relative 'service_http'

class Horoscope
  HOST = 'www.newsler.ru'
  DAILY_URL = "https://#{HOST}/horoscope"
  FAILS = [
    "мана кончилась...",
    "оракул пьян!",
    "никто не знает что тебя ждет..."
  ].freeze

  def initialize(username)
    @username = username || "hobo_kek_#{rand(1000)}"
  end

  def predict!
    daily = forecasts(DAILY_URL).values
    raise 'No daily forecasts found' if daily.empty?

    "#{@username} #{daily[get_horo_hash % daily.size]}"
  rescue => e
    LOGGER.error "#{self.class.name}#predict!: #{e.class}"
    FAILS.sample
  end

  def get_horo_hash
    @username.hash + Time.now.day
  end

  def get_sexy(sign)
    forecasts("#{DAILY_URL}/erotic")[sign.to_s.strip.downcase]
  end

  private

  def forecasts(url)
    response = ServiceHttp.get(url, open_timeout: 3, read_timeout: 5)
    doc = Nokogiri::HTML(response.body, nil, 'UTF-8')
    doc.css('.horoscope-row .horoscope-block').each_with_object({}) do |block, result|
      sign = block.at_css('.ico > span.t')&.text.to_s.strip.downcase
      text = block.at_css('.text')&.text.to_s.strip
      result[sign] = text unless sign.empty? || text.empty?
    end
  end
end
