require_relative 'test_helper'
LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

unless Settings.respond_to?(:telegram)
  Settings.singleton_class.send(:define_method, :telegram) {
    { 'token' => '12345:ABCDEF' }
  }
end

require_relative '../lib/telegram_file'

class TelegramFileTest < Minitest::Test
  FileObj = Struct.new(:file_path)

  class FakeApi
    def initialize(behavior); @behavior = behavior; end
    def getFile(file_id:); @behavior.call(file_id); end
  end

  def test_public_url_resolves_via_getFile_object_response
    api = FakeApi.new(->(fid) { FileObj.new("voice/#{fid}.ogg") })
    url = TelegramFile.public_url(api, 'VOICE1')
    assert_equal 'https://api.telegram.org/file/bot12345:ABCDEF/voice/VOICE1.ogg', url
  end

  def test_public_url_resolves_via_getFile_hash_response
    api = FakeApi.new(->(fid) { { 'result' => { 'file_path' => "audio/#{fid}.mp3" } } })
    url = TelegramFile.public_url(api, 'AUD42')
    assert_equal 'https://api.telegram.org/file/bot12345:ABCDEF/audio/AUD42.mp3', url
  end

  def test_public_url_returns_nil_when_file_path_missing
    api = FakeApi.new(->(_) { FileObj.new(nil) })
    assert_nil TelegramFile.public_url(api, 'X')
  end

  def test_public_url_returns_nil_on_exception
    api = FakeApi.new(->(_) { raise 'telegram down' })
    assert_nil TelegramFile.public_url(api, 'X')
  end

  def test_get_file_recovers_from_a_transient_tls_handshake_failure
    attempts = 0
    api = FakeApi.new(lambda do |_|
      attempts += 1
      raise Faraday::SSLError, 'SSL_connect returned=1 state=error: unexpected eof' if attempts == 1
      FileObj.new('photos/image.jpg')
    end)

    assert_match(%r{/photos/image\.jpg\z}, TelegramFile.public_url(api, 'PHOTO1'))
    assert_equal 2, attempts
  end

  def test_image_document_download_preserves_png_media_type
    png = "\x89PNG\r\n\x1a\n".b
    api = FakeApi.new(->(_) { FileObj.new('documents/generated.png') })
    HTTParty.stub(:get, Struct.new(:code, :body).new(200, png)) do
      image = TelegramFile.download_image(api, 'generated-file')
      assert_equal 'image/png', image[:media_type]
      assert_equal png, Base64.strict_decode64(image[:data])
    end
  end
end
