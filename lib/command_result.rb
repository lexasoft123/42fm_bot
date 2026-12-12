class CommandResult
  TYPES = %i[text sticker image voice audio none].freeze

  attr_reader :type, :payload, :meta

  def initialize(type: :none, payload: nil, meta: {})
    @type    = type
    @payload = payload
    @meta    = meta
  end

  def self.text(str, reply_to_message_id: nil, reply_progress: nil)
    meta = { reply_to_message_id: reply_to_message_id }
    meta[:reply_progress] = reply_progress if reply_progress
    new(type: :text, payload: str, meta: meta)
  end
  def self.sticker(id)  = new(type: :sticker, payload: id)
  def self.image(url)   = new(type: :image,   payload: url)
  def self.voice(url)   = new(type: :voice,   payload: url)
  def self.none         = new(type: :none)

  def self.audio(url, title: nil, performer: nil)
    new(type: :audio, payload: url, meta: { title: title, performer: performer })
  end
end
