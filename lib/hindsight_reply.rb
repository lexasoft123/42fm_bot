# Build Telegram entities from the small Markdown subset used in memory replies.
# Offsets are measured in UTF-16 code units, including for non-BMP characters.
module HindsightReply
  def self.telegram(markdown, limit: 600)
    body, sep, sources = markdown.rpartition("\n\nФакты чата: ")
    body = markdown if sep.empty?
    text = +''
    spans = []
    body.lines(chomp: true).each_with_index do |line, index|
      text << "\n" unless index.zero?
      heading = line.sub!(/\A\s{0,3}\#{1,6}\s+/, '')
      start = text.length
      line = line.sub(/\A\s*[-*]\s+/, '• ')
      pos = 0
      line.scan(/\*\*(.+?)\*\*|__([^_]+)__|`([^`]+)`|(?<!\w)\*([^*]+)\*(?!\w)/) do
        hit = Regexp.last_match
        text << line[pos...hit.begin(0)]
        styled = hit.captures.compact.first
        spans << [text.length, styled.length, hit[3] ? 'code' : hit[4] ? 'italic' : 'bold'] unless heading
        text << styled
        pos = hit.end(0)
      end
      text << line[pos..]
      spans << [start, text.length-start, 'bold'] if heading && text.length > start
    end
    if text.length > limit
      prefix = text[0,limit-1]
      boundary = prefix.rindex(/[.!?](?=\s)/)
      text = boundary && boundary >= limit/2 ? prefix[0..boundary] : prefix.sub(/\s+\S*\z/, '').rstrip + '…'
    end
    size = text.length
    units = ->(s) { s.encode('UTF-16LE').bytesize / 2 }
    entities = spans.filter_map do |start, len, type|
      next if start >= size
      { type: type, offset: units.call(text[0,start]), length: units.call(text[start,[len,size-start].min]) }
    end
    text += sep + sources unless sep.empty?
    {text: text}.tap { |h| h[:entities] = entities unless entities.empty? }
  end
end
