require 'base64'
require 'faraday'
require 'faraday/multipart'
require 'json'
require 'stringio'
require 'tempfile'
require 'timeout'
require 'uri'
require_relative 'model_provider_client'
require_relative 'telegram_file'

module VideoGen
  MAX_IMAGE_REFERENCES = 3
  MAX_VIDEO_REFERENCES = 1
  MAX_VIDEO_BYTES = 20_000_000 # Telegram Bot API getFile download limit.
  MAX_IMAGE_BYTES = 8 * 1024 * 1024
  MAX_PROMPT_CHARS = 2_000
  MAX_ATTEMPTS = 80
  DURATION = 5
  DEFAULT_MODEL = 'wan-3.0'.freeze
  SEEDANCE_MODEL = 'seedance-2.5-flash'.freeze
  MODELS = {
    DEFAULT_MODEL => 'alibaba/wan-3.0',
    SEEDANCE_MODEL => 'bytedance/seedance-2.5-flash'
  }.freeze
  REFERENCE_EXTENSIONS = {
    'image/jpeg' => 'jpg', 'image/png' => 'png', 'image/webp' => 'webp',
    'video/mp4' => 'mp4', 'video/quicktime' => 'mov'
  }.freeze
  MODES = { 'text' => 'text-to-video', 'image' => 'image-to-video', 'reference' => 'reference-to-video' }.freeze
  NETWORK_ERRORS = [Timeout::Error, SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError,
                    Faraday::Error, JSON::ParserError].freeze

  class InvalidInput < StandardError; end
  class UploadFailed < StandardError; end
  class ProviderUnavailable < StandardError; end
  class SubmitOutcomeUnknown < StandardError; end
  class ProviderRejected < StandardError; end

  def self.enabled?
    Settings.respond_to?(:video_gen) && Settings.video_gen['enabled'] == true && provider_configured?
  end

  def self.provider_config
    Settings.image_gen.dig('providers', 'atlas') if Settings.respond_to?(:image_gen)
  end

  def self.provider_configured?
    cfg = provider_config
    cfg.is_a?(Hash) && %w[api_url api_key].all? { |key| cfg[key].is_a?(String) && !cfg[key].strip.empty? }
  end

  def self.valid_sources?(mode, images, videos)
    return false if images.size > MAX_IMAGE_REFERENCES || videos.size > MAX_VIDEO_REFERENCES

    case mode
    when 'text' then images.empty? && videos.empty?
    when 'image' then images.one? && videos.empty?
    when 'reference' then images.any? || videos.any?
    else false
    end
  end

  def self.https_media_url?(value)
    return false unless value.is_a?(String) && value.bytesize.between?(1, 4_096)

    uri = URI.parse(value)
    uri.is_a?(URI::HTTPS) && !uri.host.to_s.empty? && !uri.userinfo && uri.port == 443
  rescue URI::InvalidURIError
    false
  end

  def self.image_bytes(image)
    data = image[:data] if image.is_a?(Hash)
    unless data.is_a?(String) && data.bytesize.between?(1, 4 * (MAX_IMAGE_BYTES + 2) / 3)
      raise InvalidInput, 'invalid_image_reference'
    end

    bytes = Base64.strict_decode64(data)
    mime = TelegramFile.image_mime_type(bytes)
    unless bytes.bytesize <= MAX_IMAGE_BYTES && %w[image/jpeg image/png image/webp].include?(mime)
      raise InvalidInput, 'invalid_image_reference'
    end

    [bytes, mime]
  rescue ArgumentError
    raise InvalidInput, 'invalid_image_reference'
  end

  # Resolve internally so the Telegram bot-token file URL never reaches Atlas.
  def self.with_telegram_video(api, file_id, chat_id:)
    url = TelegramFile.public_url(api, file_id, chat_id: chat_id)
    raise InvalidInput, 'video_reference_unavailable' unless url

    Tempfile.create(['atlas-video-reference', '.mp4']) do |file|
      file.binmode
      size = 0
      response = Timeout.timeout(40) do
        HTTParty.get(url, timeout: 25, no_follow: true, stream_body: true) do |chunk|
          size += chunk.bytesize
          raise InvalidInput, 'video_reference_too_large' if size > MAX_VIDEO_BYTES
          file.write(chunk)
        end
      end
      file.rewind
      header = file.read(12)
      unless response.code == 200 && header&.bytesize == 12 && header.byteslice(4, 4) == 'ftyp'
        raise InvalidInput, 'invalid_video_reference'
      end
      media_type = header.byteslice(8, 4) == 'qt  ' ? 'video/quicktime' : 'video/mp4'
      file.rewind
      yield file, media_type
    end
  rescue *NETWORK_ERRORS
    raise InvalidInput, 'video_reference_unavailable'
  end

  class AtlasAdapter
    def initialize
      raise ProviderUnavailable, 'video_provider_unavailable' unless VideoGen.provider_configured?
      @cfg = VideoGen.provider_config
      @client = ModelProviderClient.new(@cfg, tag: 'AtlasVideo')
    end

    def upload_reference(file, media_type)
      response = Faraday.new(url: @cfg.fetch('api_url')) do |faraday|
        faraday.request :multipart
        faraday.adapter Faraday.default_adapter
      end.post('/api/v1/model/uploadMedia') do |request|
        request.headers['Authorization'] = "Bearer #{@cfg.fetch('api_key')}"
        request.options.open_timeout = 10
        request.options.timeout = 45
        extension = REFERENCE_EXTENSIONS.fetch(media_type)
        request.body = { file: Faraday::UploadIO.new(file, media_type, "reference.#{extension}") }
      end
      data = JSON.parse(response.body, exception: false) if response.success?
      if data.is_a?(Hash)
        media = data['data']
        url = media['download_url'] || media['url'] if media.is_a?(Hash)
        url ||= data['url']
      end
      return url if VideoGen.https_media_url?(url)

      raise UploadFailed, 'video_reference_upload_failed'
    rescue *NETWORK_ERRORS
      raise UploadFailed, 'video_reference_upload_failed'
    end

    def submit(prompt:, mode:, images:, videos:, model:)
      body = { model: "#{MODELS.fetch(model)}/#{MODES.fetch(mode)}", prompt: prompt, duration: DURATION,
               resolution: '720p' }
      seedance = model == SEEDANCE_MODEL
      body[:output_format] = 'mp4' if seedance
      body[:ratio] = 'adaptive' if seedance || mode != 'image'
      case mode
      when 'image'
        body[:image] = images.first
      when 'reference'
        if seedance
          body[:omni_reference_task_type] = 'reference'
          body[:reference_images] = images unless images.empty?
          body[:reference_videos] = videos unless videos.empty?
        else
          body[:refers] = images.map { |url| { url: url, type: 'image' } } +
                          videos.map { |url| { url: url, type: 'video' } }
        end
      end
      response = @client.post('/api/v1/model/generateVideo', body)
      result = prediction(response)
      id = result && result['id']
      return id if valid_prediction_id?(id)

      raise SubmitOutcomeUnknown, 'video_submit_outcome_unknown'
    rescue ModelProviderClient::HttpError => error
      if error.status.between?(400, 499) && error.status != 408
        raise ProviderRejected, 'video_provider_rejected'
      end
      raise SubmitOutcomeUnknown, 'video_submit_outcome_unknown'
    rescue *NETWORK_ERRORS
      raise SubmitOutcomeUnknown, 'video_submit_outcome_unknown'
    end

    def poll(external_id)
      return :failed unless valid_prediction_id?(external_id)

      code, response = @client.get("/api/v1/model/prediction/#{external_id}")
      return :pending unless code == 200
      result = prediction(response)
      case result && result['status']
      when 'completed', 'succeeded'
        outputs = result['outputs']
        url = outputs.first if outputs.is_a?(Array)
        VideoGen.https_media_url?(url) ? url : :failed
      when 'failed', 'canceled', 'cancelled'
        :failed
      else
        :pending
      end
    rescue *NETWORK_ERRORS
      :pending
    end

    private

    def prediction(response)
      return unless response.is_a?(Hash)

      response['data'].is_a?(Hash) ? response['data'] : response
    end

    def valid_prediction_id?(value)
      value.is_a?(String) && value.match?(/\A[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z/)
    end
  end
end
