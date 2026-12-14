require_relative 'telegram_file'

# Stickers and animations are vision inputs, never editable photo sources.
module TelegramVisualAttachment
  DEFAULT_PROMPT = 'опиши вложение.'
  UNAVAILABLE_REPLY = 'Не удалось рассмотреть вложение. Попробуй прислать его кадр как фото.'

  module_function

  def present?(message)
    !source(message).nil?
  end

  def history_label(message)
    case source(message)&.last
    when :sticker then '[Стикер]'
    when :animation then '[GIF]'
    end
  end

  def preview(api, message, chat_id:)
    media, kind = source(message)
    return unless media

    candidates = []
    candidates << [media, false] if kind == :sticker && !media.is_animated && !media.is_video
    candidates << [media.thumbnail, true] if media.thumbnail

    candidates.each do |file, thumbnail|
      next if file.file_size.to_i > TelegramFile::MAX_PREVIEW_BYTES
      next unless file.file_id.is_a?(String) && !file.file_id.empty?

      pixels = TelegramFile.download_visual_preview(api, file.file_id, chat_id: chat_id)
      return pixels.merge(kind: kind, thumbnail: thumbnail) if pixels
    end
    nil
  end

  def source(message)
    return [message.sticker, :sticker] if message&.respond_to?(:sticker) && message.sticker
    return [message.animation, :animation] if message&.respond_to?(:animation) && message.animation
  end
  private_class_method :source
end
