require 'timeout'

module TelegramGroupMentions
  module_function

  def prompt(message, api)
    return unless %w[group supergroup].include?(message.chat.type) && !message.from&.is_bot

    source = (message.text || message.caption).to_s
    return if source.lstrip.start_with?('/')

    entities = (message.text ? message.entities : message.caption_entities).to_a
    mentions = entities.select { |entity| entity.type == 'mention' }
    return if mentions.empty?

    username = bot_username(api)
    return unless username

    text = source.encode(Encoding::UTF_16LE)
    matched = mentions.select do |entity|
      next false if entity.offset.negative? || !entity.length.positive?
      next false if (entity.offset + entity.length) * 2 > text.bytesize

      part = text.byteslice(entity.offset * 2, entity.length * 2)
      part&.valid_encoding? && part.encode(Encoding::UTF_8).casecmp?("@#{username}")
    end
    return if matched.empty?

    matched.sort_by(&:offset).reverse_each do |entity|
      text = text.byteslice(0, entity.offset * 2) +
        text.byteslice((entity.offset + entity.length) * 2..)
    end
    text.encode(Encoding::UTF_8).strip
  end

  # Records created before mention tracking have text but no Telegram entities.
  # Treat a standalone old mention as already present on those records.
  def mentioned_in_legacy_text?(text, api)
    username = bot_username(api)
    username && text.to_s.match?(/(?<![a-z0-9_@])@#{Regexp.escape(username)}(?![a-z0-9_])/i)
  end

  def bot_username(api)
    return unless api&.respond_to?(:get_me)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return @username if @username_api.equal?(api) && (@username || now < @username_retry)

    @username_api = api
    @username = nil
    @username_retry = now + 30
    info = Timeout.timeout(2) { api.get_me }
    @username = if info.respond_to?(:username)
      info.username
    elsif info.is_a?(Hash)
      info.dig('result', 'username') || info['username']
    end
  rescue StandardError => e
    LOGGER.warn "Telegram bot username unavailable: #{e.class}"
    nil
  end
end
