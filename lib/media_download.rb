module MediaDownload
  # Download a public URL to a Tempfile. Returns the open Tempfile (binmode,
  # rewound) on 200, or nil on any failure. Caller is responsible for closing
  # and unlinking. `suffix` controls the tempfile extension (e.g. '.mp3', '.png').
  def download_to_tempfile(url, filename, chat_id: nil, suffix: '.mp3', strict_mp3: false)
    return if strict_mp3 && !url.to_s.start_with?('https://')
    response = HTTParty.get(url, timeout: 60, **(strict_mp3 ? { no_follow: true } : {}))
    unless response.code == 200
      LOGGER.warn "[chat=#{chat_id}] #{self.class.name} download_to_tempfile: HTTP #{response.code}"
      return nil
    end

    if strict_mp3
      # A CDN error page or interrupted response can also have HTTP status 200.
      bytes = response.body
      return unless bytes && bytes.bytesize.between?(4, 25_000_000)
      return unless bytes.start_with?('ID3') || (bytes.getbyte(0) == 0xff && bytes.getbyte(1) & 0xe0 == 0xe0)
      header = response.headers
      if header['content-length'] && header.fetch('content-encoding', 'identity') == 'identity'
        return unless bytes.bytesize == header['content-length'].to_i
      end
    end

    tmp = Tempfile.new(['media_', suffix], '/tmp')
    tmp.binmode
    tmp.write(response.body)
    tmp.rewind
    LOGGER.debug "[chat=#{chat_id}] #{self.class.name} download_to_tempfile: #{response.body.bytesize} bytes → #{filename}"
    tmp
  rescue => e
    LOGGER.warn "[chat=#{chat_id}] #{self.class.name} download_to_tempfile failed: #{e.class}"
    nil
  end
end
