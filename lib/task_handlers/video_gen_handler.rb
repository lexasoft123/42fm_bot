require_relative '../video_gen'
require_relative '../task_runner'
require_relative 'suno_delivery'
require_relative 'task_delivery_errors'

class VideoGenTaskHandler
  include SunoDelivery

  MAX_DELIVERY_TRIES = 3
  MAX_PERSISTENCE_TRIES = 3
  CAPTION = '🎬 Видео'.freeze

  def call(task, api)
    return :done if task.status == 'done'
    return :failed unless task.status == 'pending'

    params = task.params_hash
    return persist_delivery(task, params) if params['delivery_receipt']
    return fail_task(task, params, 'video_delivery_outcome_unknown') if params['delivery_in_flight']
    return deliver(task, api, params) if params['output_url']
    return poll(task, params) if task.external_id
    return fail_task(task, params, 'video_submit_outcome_unknown') if params['submit_in_flight']

    submit(task, api, params)
  rescue VideoGen::ProviderUnavailable
    fail_task(task, params, 'video_provider_unavailable')
  end

  private

  def submit(task, api, params)
    prompt = params['prompt']
    mode = params['mode']
    model = params.fetch('model', VideoGen::SEEDANCE_MODEL) # Jobs queued before model selection used Seedance.
    raise VideoGen::InvalidInput, 'invalid_video_model' unless VideoGen::MODELS.key?(model)
    images = file_ids(params.fetch('image_file_ids', []))
    videos = file_ids(params.fetch('video_file_ids', []))
    unless prompt.is_a?(String) && prompt.strip.length.between?(1, VideoGen::MAX_PROMPT_CHARS) &&
           VideoGen.valid_sources?(mode, images, videos)
      raise VideoGen::InvalidInput, 'invalid_video_request'
    end

    adapter = VideoGen::AtlasAdapter.new
    images = images.map do |id|
      bytes, mime = VideoGen.image_bytes(TelegramFile.download_image(api, id, chat_id: task.chat_id))
      if model == VideoGen::SEEDANCE_MODEL
        "data:#{mime};base64,#{Base64.strict_encode64(bytes)}"
      else
        adapter.upload_reference(StringIO.new(bytes), mime)
      end
    end
    videos = videos.map do |id|
      VideoGen.with_telegram_video(api, id, chat_id: task.chat_id) { |file, mime| adapter.upload_reference(file, mime) }
    end

    # Never submit again after a crash or an unconfirmed paid response.
    params['submit_in_flight'] = true
    task.update_lifecycle!('processing', params: params.to_json)
    id = adapter.submit(prompt: prompt.strip, mode: mode, images: images, videos: videos, model: model)
    params.delete('submit_in_flight')
    task.update!(external_id: id, params: params.to_json)
    :pending
  rescue VideoGen::InvalidInput, VideoGen::UploadFailed, VideoGen::SubmitOutcomeUnknown, VideoGen::ProviderRejected => error
    fail_task(task, params, error.message)
  end

  def file_ids(value)
    unless value.is_a?(Array) && value.all? { |id| id.is_a?(String) && id.bytesize.between?(1, 512) && !id.strip.empty? }
      raise VideoGen::InvalidInput, 'invalid_video_references'
    end

    value
  end

  def poll(task, params)
    result = VideoGen::AtlasAdapter.new.poll(task.external_id)
    return :pending if result == :pending
    return fail_task(task, params, 'video_generation_failed') if result == :failed

    params['output_url'] = result
    task.update_lifecycle!('delivering', params: params.to_json, delivery_status: 'pending', attempts: 0)
    :pending
  end

  def deliver(task, api, params)
    return fail_task(task, params, 'invalid_video_output') unless VideoGen.https_media_url?(params['output_url'])

    send_args = { chat_id: task.chat_id, video: params.fetch('output_url'), caption: CAPTION, supports_streaming: true }
    send_args.merge!(forum_send_params(params))
    origin = params['origin_message_id']
    if origin.is_a?(Integer) && origin.positive?
      send_args[:reply_parameters] = { message_id: origin, allow_sending_without_reply: true }.to_json
    end

    # Retry only failures known to precede a send. Telegram has no sendVideo
    # idempotency key and a lost acknowledgement cannot be safely replayed.
    params['delivery_in_flight'] = true
    task.update_lifecycle!('delivering', params: params.to_json)
    response = send_video(api, send_args, task, params)
    return response if Symbol === response

    message = telegram_messages(response, expected_count: 1)&.first
    receipt = telegram_receipt(message, forum_thread_id: params['forum_thread_id']) if message
    return fail_task(task, params, 'video_delivery_outcome_unknown') unless receipt

    file_id = video_file_id(message)
    receipt['video_file_id'] = file_id if file_id
    params['delivery_receipt'] = receipt
    params.delete('delivery_in_flight')
    params.delete('output_url')
    task.update_lifecycle!('persisting_delivery', params: params.to_json, delivery_status: 'delivered')
    :pending
  end

  def send_video(api, args, task, params)
    api.sendVideo(**args)
  rescue StandardError => error
    rejected = TaskDeliveryErrors.definitive_telegram_rejection?(error)
    return fail_task(task, params, 'video_delivery_rejected', 'failed') if rejected

    rate_limited = TaskDeliveryErrors.exception_chain(error).any? { |cause| TaskDeliveryErrors.telegram_error_code(cause) == 429 }
    if rate_limited || TaskDeliveryErrors.pre_send_connection_error?(error)
      params.delete('delivery_in_flight')
      params['delivery_tries'] = params['delivery_tries'].to_i + 1
      return fail_task(task, params, 'video_delivery_unavailable', 'failed') if params['delivery_tries'] >= MAX_DELIVERY_TRIES

      task.mark_retrying!(params: params.to_json, delivery_status: 'pending')
      :pending
    else
      fail_task(task, params, 'video_delivery_outcome_unknown')
    end
  end

  def video_file_id(message)
    video = if message.respond_to?(:video)
      message.video
    elsif message.is_a?(Hash)
      message['video'] || message[:video]
    end
    id = if video.respond_to?(:file_id)
      video.file_id
    elsif video.is_a?(Hash)
      video['file_id'] || video[:file_id]
    end
    id if id.is_a?(String) && id.bytesize.between?(1, 512)
  end

  def persist_delivery(task, params)
    receipt = params.fetch('delivery_receipt')
    id = receipt.fetch('message_id')
    row = Message.find_by(chat_id: task.chat_id, message_id: id, role: 'bot')
    unless row
      args = { chat_id: task.chat_id, body: CAPTION, response: receipt_response(receipt),
               reply_to: params['origin_message_id'], bg_task_external_id: task.external_id,
               message_thread_id: params['forum_thread_id'] }
      args[:video_file_id] = receipt['video_file_id'] if receipt['video_file_id']
      row = Message.persist_bot_reply(**args)
    end
    if row&.persisted?
      task.mark_done!({ message_id: id }, delivery_status: 'delivered')
      return :done
    end

    params['persistence_tries'] = params['persistence_tries'].to_i + 1
    if params['persistence_tries'] >= MAX_PERSISTENCE_TRIES
      return fail_task(task, params, 'video_persistence_failed', 'delivered')
    end
    task.mark_retrying!(params: params.to_json, delivery_status: 'delivered')
    :pending
  end

  def fail_task(task, params, reason, delivery_status = 'unknown')
    params.delete('output_url')
    task.update!(params: params.to_json, status: 'failed', lifecycle_phase: 'failed',
                 delivery_status: delivery_status, result: { error: reason }.to_json)
    :failed
  end
end

TaskRunner.register('video_generate', VideoGenTaskHandler)
