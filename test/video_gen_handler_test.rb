require_relative 'test_helper'
require 'minitest/mock'
require 'ostruct'
require_relative '../lib/task_handlers/video_gen_handler'

LOGGER = Logger.new(IO::NULL) unless defined?(LOGGER)

module Settings
  def self.image_gen
    { 'providers' => { 'atlas' => { 'api_url' => 'https://api.atlascloud.ai', 'api_key' => 'test-key' } } }
  end
end

class VideoGenHandlerTest < BotTest
  OUTPUT = 'https://cdn.example.com/output.mp4?signature=test'.freeze
  IMAGE_URL = 'https://uploads.example.com/reference.jpg?signature=test'.freeze
  CLIP_URL = 'https://uploads.example.com/reference.mp4?signature=test'.freeze
  MP4_HEADER = "\x00\x00\x00\x18ftypisom".b.freeze

  def test_worker_registers_the_video_task_type
    assert_equal VideoGenTaskHandler, TaskRunner.handler_for('video_generate')
  end

  def test_atlas_uses_the_endpoint_and_fields_for_each_mode
    cases = [
      ['wan-3.0', 'text', [], [], { model: 'alibaba/wan-3.0/text-to-video', ratio: 'adaptive' }],
      ['wan-3.0', 'image', [IMAGE_URL], [], { model: 'alibaba/wan-3.0/image-to-video', image: IMAGE_URL }],
      ['wan-3.0', 'reference', [IMAGE_URL], [CLIP_URL],
       { model: 'alibaba/wan-3.0/reference-to-video', ratio: 'adaptive',
         refers: [{ url: IMAGE_URL, type: 'image' }, { url: CLIP_URL, type: 'video' }] }],
      ['seedance-2.5-flash', 'text', [], [],
       { model: 'bytedance/seedance-2.5-flash/text-to-video', ratio: 'adaptive', output_format: 'mp4' }],
      ['seedance-2.5-flash', 'image', ['image-uri'], [],
       { model: 'bytedance/seedance-2.5-flash/image-to-video', ratio: 'adaptive', output_format: 'mp4', image: 'image-uri' }],
      ['seedance-2.5-flash', 'reference', ['image-uri'], [CLIP_URL],
       { model: 'bytedance/seedance-2.5-flash/reference-to-video', ratio: 'adaptive', output_format: 'mp4',
         reference_images: ['image-uri'], reference_videos: [CLIP_URL], omni_reference_task_type: 'reference' }]
    ]
    common = { prompt: 'кот на Луне', duration: 5, resolution: '720p' }
    cases.each do |model, mode, images, videos, fields|
      client = Minitest::Mock.new
      client.expect(:post, { 'data' => { 'id' => 'prediction-1' } }, ['/api/v1/model/generateVideo', common.merge(fields)])
      ModelProviderClient.stub(:new, client) do
        assert_equal 'prediction-1', VideoGen::AtlasAdapter.new.submit(prompt: 'кот на Луне', mode: mode,
                                                                      images: images, videos: videos, model: model)
      end
      client.verify
    end
  end

  def test_telegram_clip_is_reuploaded_with_atlas_auth_and_without_token_url
    downloads = []
    download = lambda do |url, **options, &stream|
      downloads << url
      assert_equal true, options.fetch(:no_follow)
      stream.call(MP4_HEADER)
      stream.call('dummy-bytes')
      OpenStruct.new(code: 200)
    end
    request = OpenStruct.new(options: OpenStruct.new, headers: {})
    atlas_upload = Object.new
    atlas_upload.define_singleton_method(:post) do |path, &configure|
      raise unless path == '/api/v1/model/uploadMedia'
      configure.call(request)
      OpenStruct.new(success?: true, body: { 'code' => 200, 'data' => { 'download_url' => CLIP_URL } }.to_json)
    end
    telegram_url = 'https://api.telegram.org/file/bot-only-for-telegram/source.mp4'
    TelegramFile.stub(:public_url, telegram_url) do
      HTTParty.stub(:get, download) do
        Faraday.stub(:new, ->(**_opts) { atlas_upload }) do
          VideoGen.with_telegram_video(Object.new, 'saved-file', chat_id: 123) do |file, mime|
            assert_equal 'video/mp4', mime
            assert_equal CLIP_URL, VideoGen::AtlasAdapter.new.upload_reference(file, mime)
            assert_equal MP4_HEADER + 'dummy-bytes', request.body.fetch(:file).io.read
          end
        end
      end
    end
    assert_equal [telegram_url], downloads
    assert_equal 'Bearer test-key', request.headers.fetch('Authorization')
    refute_includes request.body.inspect, 'bot-only-for-telegram'
  end

  def test_paid_result_is_cached_then_delivery_receipt_is_persisted_without_a_second_send
    provider = Minitest::Mock.new
    provider.expect(:submit, 'prediction-1', [], prompt: 'кот на Луне', mode: 'text', images: [], videos: [], model: 'seedance-2.5-flash')
    provider.expect(:poll, :pending, ['prediction-1'])
    provider.expect(:poll, OUTPUT, ['prediction-1'])
    telegram = Minitest::Mock.new
    telegram.expect(:sendVideo, { 'result' => { 'message_id' => 871, 'video' => { 'file_id' => 'fresh-clip' } } }, [],
                    chat_id: 123, video: OUTPUT, caption: '🎬 Видео', supports_streaming: true,
                    message_thread_id: 3, reply_parameters: '{"message_id":88,"allow_sending_without_reply":true}')
    task = make_task
    VideoGen::AtlasAdapter.stub(:new, provider) do
      assert_equal :pending, run_fresh(task, telegram) # submit
      assert_equal :pending, run_fresh(task, telegram) # poll
      assert_equal :pending, run_fresh(task, telegram) # cache provider result
      assert_equal :pending, run_fresh(task, telegram) # send
      awaiting = BackgroundTask.find(task.id)
      assert_equal 'persisting_delivery', awaiting.lifecycle_phase
      assert_equal 'delivered', awaiting.delivery_status
      refute_includes awaiting.params, 'signature=test'
      assert_equal 'fresh-clip', awaiting.params_hash.dig('delivery_receipt', 'video_file_id')
      Message.stub(:persist_bot_reply, nil) { assert_equal :pending, run_fresh(task, telegram) }
      assert_equal :done, run_fresh(task, telegram)
      assert_equal :done, run_fresh(task, telegram)
    end
    telegram.verify
    provider.verify
    media = Message.find_by!(chat_id: 123, message_id: 871, role: 'bot')
    assert_equal 3, media.message_thread_id
    assert_equal 88, media.reply_to_message_id
    assert_equal 'fresh-clip', media.attachment_video_file_id
    assert_equal 'delivered', BackgroundTask.find(task.id).delivery_status
  end

  def test_worker_passes_chosen_still_and_uploaded_clip_as_references
    provider = Minitest::Mock.new
    jpeg = "\xff\xd8\xffimage".b
    still = Base64.strict_encode64(jpeg)
    provider.expect(:upload_reference, IMAGE_URL) do |file, mime|
      file.is_a?(StringIO) && file.read == jpeg && mime == 'image/jpeg'
    end
    provider.expect(:upload_reference, CLIP_URL, [:downloaded_file, 'video/mp4'])
    provider.expect(:submit, 'prediction-2', [], prompt: 'Движение как в @Video1, декор как у @Image1', mode: 'reference',
                    images: [IMAGE_URL], videos: [CLIP_URL], model: 'wan-3.0')
    task = make_task('model' => 'wan-3.0', 'mode' => 'reference', 'prompt' => 'Движение как в @Video1, декор как у @Image1',
                     'image_file_ids' => ['photo-id'], 'video_file_ids' => ['video-id'])
    load_clip = lambda do |_api, id, chat_id:, &upload|
      assert_equal ['video-id', 123], [id, chat_id]
      upload.call(:downloaded_file, 'video/mp4')
    end
    load_still = lambda do |_api, id, chat_id:|
      assert_equal ['photo-id', 123], [id, chat_id]
      { data: still, media_type: 'image/jpeg' }
    end
    VideoGen::AtlasAdapter.stub(:new, provider) do
      VideoGen.stub(:with_telegram_video, load_clip) do
        TelegramFile.stub(:download_image, load_still) { assert_equal :pending, run_fresh(task) }
      end
    end
    provider.verify
    assert_equal 'prediction-2', task.reload.external_id
  end

  def test_missing_reference_never_submits_or_falls_back_to_prompt_only
    task = make_task('model' => 'wan-3.0', 'mode' => 'image', 'image_file_ids' => ['unavailable'])
    empty_provider = Object.new
    VideoGen::AtlasAdapter.stub(:new, empty_provider) do
      TelegramFile.stub(:download_image, nil) { assert_equal :failed, run_fresh(task) }
    end
    assert_equal 'invalid_image_reference', task.reload.result_hash.fetch('error')
    assert_nil task.external_id
  end

  def test_unconfirmed_paid_submission_is_never_replayed_after_a_restart
    task = make_task('submit_in_flight' => true)
    VideoGen::AtlasAdapter.stub(:new, -> { flunk 'provider must not be called a second time' }) do
      assert_equal :failed, run_fresh(task)
    end
    assert_equal 'video_submit_outcome_unknown', task.reload.result_hash.fetch('error')
  end

  def test_malformed_telegram_acknowledgement_is_never_retried
    telegram = Minitest::Mock.new
    telegram.expect(:sendVideo, { 'message_id' => '871' }, [], chat_id: 123, video: OUTPUT,
                    caption: '🎬 Видео', supports_streaming: true, message_thread_id: 3,
                    reply_parameters: '{"message_id":88,"allow_sending_without_reply":true}')
    task = make_task('output_url' => OUTPUT)
    assert_equal :failed, run_fresh(task, telegram)
    assert_equal :failed, run_fresh(task, telegram)
    telegram.verify
    task = BackgroundTask.find(task.id)
    assert_equal 'unknown', task.delivery_status
    assert_equal 'video_delivery_outcome_unknown', task.result_hash.fetch('error')
    refute_includes task.params, 'signature=test'
  end

  private

  def make_task(params = {})
    defaults = { 'mode' => 'text', 'prompt' => 'кот на Луне', 'origin_message_id' => 88, 'forum_thread_id' => 3 }
    BackgroundTask.create!(chat_id: 123, task_type: 'video_generate', params: defaults.merge(params).to_json,
                           max_attempts: VideoGen::MAX_ATTEMPTS)
  end

  def run_fresh(task, api = Object.new)
    VideoGenTaskHandler.new.call(BackgroundTask.find(task.id), api)
  end
end
