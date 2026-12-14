require 'httparty'
require 'base64'
require 'timeout'
require_relative 'task_handlers/task_delivery_errors'

module TelegramFile
  MAX_PREVIEW_BYTES = 1_048_576
  PREVIEW_SECONDS = 8

  # Resolve a Telegram file_id to a publicly-fetchable URL via getFile.
  # Returns nil on failure.
  #
  # **Security:** the returned URL contains the bot token in its path
  # (`https://api.telegram.org/file/bot<TOKEN>/<file_path>`). Forwarding
  # this URL to a third party (e.g. Suno) exposes the bot token to that
  # third party's logs / analytics. Same risk profile as the chat-visible
  # URL produced by MessageResponder#process_voice_message — rotate via
  # @BotFather if you suspect leakage.
  def self.public_url(api, file_id, chat_id: nil)
    file = TaskDeliveryErrors.with_connection_retry { api.getFile(file_id: file_id) }
    file_path = file.respond_to?(:file_path) ? file.file_path : file.dig('result', 'file_path')
    return nil unless file_path

    token = Settings.telegram['token']
    "https://api.telegram.org/file/bot#{token}/#{file_path}"
  rescue => e
    LOGGER.warn "[chat=#{chat_id}] TelegramFile.public_url failed: #{e.class}" if defined?(LOGGER)
    nil
  end

  # Download an image file_id and return the vision-block payload shape used
  # by Agent::Runner / GptMaster: { data: <base64>, media_type: 'image/jpeg' }.
  # Telegram photos normally use JPEG. Image documents preserve their format.
  # Shared by Commands::GptChat (current-message vision) and the view_image
  # agent tool (historical images). Same bot-token-in-URL caveat as
  # public_url — the URL never leaves this process here.
  def self.download_image(api, file_id, chat_id: nil)
    url = public_url(api, file_id, chat_id: chat_id)
    return nil unless url

    response = TaskDeliveryErrors.with_connection_retry { HTTParty.get(url, timeout: 30) }
    return nil unless response.code == 200

    LOGGER.debug "[chat=#{chat_id}] TelegramFile.download_image: downloaded #{response.body.bytesize} bytes" if defined?(LOGGER)
    { data: Base64.strict_encode64(response.body), media_type: image_mime_type(response.body) || 'image/jpeg' }
  rescue => e
    LOGGER.warn "[chat=#{chat_id}] TelegramFile.download_image failed: #{e.class}" if defined?(LOGGER)
    nil
  end

  def self.download_visual_preview(api, file_id, chat_id:)
    Timeout.timeout(PREVIEW_SECONDS) do
      url = public_url(api, file_id, chat_id: chat_id)
      return nil unless url

      bytes = +''.b
      response = HTTParty.get(url, timeout: PREVIEW_SECONDS, stream_body: true, no_follow: true) do |fragment|
        return nil if bytes.bytesize + fragment.bytesize > MAX_PREVIEW_BYTES

        bytes << fragment.b
      end
      return nil unless response.code == 200

      mime = image_mime_type(bytes)
      return { data: Base64.strict_encode64(bytes), media_type: mime } if %w[image/jpeg image/png image/webp].include?(mime)
    end
    nil
  rescue => e
    LOGGER.warn "[chat=#{chat_id}] TelegramFile.download_visual_preview failed: #{e.class}" if defined?(LOGGER)
    nil
  end

  def self.image_mime_type(bytes)
    header = bytes.to_s.b
    return 'image/jpeg' if header.start_with?("\xff\xd8\xff".b)
    return 'image/png' if header.start_with?("\x89PNG\r\n\x1a\n".b)
    return 'image/gif' if header.start_with?('GIF87a', 'GIF89a')
    return 'image/webp' if header.start_with?('RIFF') && header.byteslice(8, 4) == 'WEBP'
  end
end
