# Telegram can send a formatted post with no plain text or caption.
# Render visible text once for routing and history. Ignore hidden link
# targets, button actions and thinking blocks.
class TelegramRichInput
  def self.normalize(message)
    return message unless message.is_a?(Telegram::Bot::Types::Message)

    changes = {}
    if message.rich_message && message.text.to_s.empty? && message.caption.to_s.empty?
      changes = new.render(message.rich_message.blocks)
    end
    parent = message.reply_to_message
    if parent&.rich_message
      normalized = normalize(parent)
      changes[:reply_to_message] = normalized unless normalized.equal?(parent)
    end
    changes.empty? ? message : message.new(changes)
  end

  def render(nodes)
    @text = +''
    @entities = []
    blocks(nodes)
    @text.chomp!
    @text.strip.empty? ? {} : { text: @text, entities: @entities }
  end

  private

  def line
    @text << "\n" unless @text.empty? || @text.end_with?("\n")
  end

  def blocks(nodes, inline_first: false)
    nodes.each_with_index do |node, index|
      line unless inline_first && index.zero?
      case node.type
      when 'paragraph', 'heading', 'footer' then inline(node.text)
      when 'list'
        node.items.each do |item|
          line
          @text << (item.label.empty? ? '•' : item.label) << ' '
          blocks(item.blocks, inline_first: true)
        end
      when 'blockquote', 'expandable_blockquote'
        @text << self.class.new.render(node.blocks)[:text].to_s.gsub(/^/, '> ')
      when 'pullquote'
        @text << '> '
        inline(node.text, mentions: false)
      when 'pre'
        @text << "```\n"
        inline(node.text, mentions: false)
        @text << "\n```"
      when 'details'
        inline(node.summary)
        blocks(node.blocks)
      when 'table'
        node.cells.each do |row|
          line
          row.each_with_index do |cell, i|
            @text << ' | ' if i.positive?
            inline(cell.text)
          end
        end
      when 'mathematical_expression' then @text << node.expression
      else
        inline(node.caption.text) if node.respond_to?(:caption) && node.caption.respond_to?(:text)
      end
    end
  end

  def units
    @text.encode(Encoding::UTF_16LE).bytesize / 2
  end

  def inline(node, mentions: true)
    case node
    when String then @text << node
    when Array then node.each { |part| inline(part, mentions: mentions) }
    when Telegram::Bot::Types::RichTextCode
      @text << '`'
      inline(node.text, mentions: false)
      @text << '`'
    when Telegram::Bot::Types::RichTextMention
      start = units
      inline(node.text, mentions: false)
      @entities << { type: 'mention', offset: start, length: units - start } if mentions
    else
      if node.respond_to?(:text)
        inline(node.text, mentions: mentions)
      elsif node.respond_to?(:alternative_text)
        @text << node.alternative_text
      elsif node.respond_to?(:expression)
        @text << node.expression
      end
    end
  end
end
