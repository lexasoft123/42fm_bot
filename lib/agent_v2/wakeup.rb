require_relative 'image_retry'

module AgentV2
  # The model supplies a time and a note, never the identity, request or permissions.
  module Wakeup
    NAME = 'schedule_wakeup'.freeze
    TYPE = 'agent_wakeup'.freeze
    FIELDS = %i[text original_request_text memory_question context chat_id message_id requester_uid
                reply_to_message_id forum_chat forum_thread_id private_chat photo_source_present
                photo_source_message_id audio video_references visual_preview image excluded_tools
                local_chat_lookup public_nickname_search].freeze
    module_function

    def definition(conversation)
      fields = { 'delay_seconds' => { type: 'integer', minimum: 1, maximum: 86_400 },
                 'reason' => { type: 'string', minLength: 1, maxLength: 500 } }
      conversation.definition(NAME, 'Один раз продолжить этот запрос через указанное число секунд. ' \
        'Укажи цель, без личных данных. Вызови отдельно. Не повторяет выполненные действия.',
        { type: 'object', additionalProperties: false, properties: fields, required: fields.keys })
    end

    def origin(options)
      scope = Message.where(chat_id: options[:chat_id], message_id: options[:message_id],
                            user_uid: options[:requester_uid], role: 'user', forwarded: [nil, false])
      scope = scope.where(message_thread_id: options[:forum_thread_id]) if options[:forum_chat] || options[:forum_thread_id]
      message = scope.first
      return if options[:original_request_text].present? && message&.body != options[:original_request_text]

      message
    end

    def schedule(options, input, retry_image)
      request = options.slice(*FIELDS)
      message = origin(request)
      return unless message && input['reason'].strip.present?
      if request.dig(:video_references, request[:photo_source_message_id], :image_file_id)
        request.delete(:image)
      end
      chat_id = request.fetch(:chat_id)
      id = request.fetch(:message_id)
      delay = [input.fetch('delay_seconds'), retry_image&.fetch(:delay).to_i].max
      params = { event_type: TYPE, request: request, reason: input['reason'].strip,
                 role: options[:user].role, original_row: message.id, edited_at: message.edited_at,
                 request_date: message.created_at.getlocal.to_date.iso8601,
                 image_sources: retry_image&.fetch(:sources),
                 forum_thread_id: request[:forum_thread_id], origin_message_id: id }
      ImageRetry.serialized(chat_id) do
        key = retry_image&.fetch(:key)
        if key
          next if BackgroundTask.agent_media_for_message(chat_id, id).exists?
          previous = ImageRetry.images(key).order(id: :desc).first
          next if previous && (previous.updated_at >= message.created_at || ImageRetry.unresolved?(previous))
          next if ImageRetry.timers(key).exists?(status: 'pending')
        end
        BackgroundTask.create!(task_type: TYPE, chat_id: chat_id, external_id: "wake:#{id}",
          image_retry_key: key, run_at: Time.now + delay, max_attempts: 4, params: params.to_json)
      end
    rescue ActiveRecord::RecordNotUnique
      BackgroundTask.find_by(chat_id: chat_id, task_type: TYPE, external_id: "wake:#{id}", status: 'pending')
    end

    def authorized_request(task)
      p = task.params_hash
      options = p.fetch('request').symbolize_keys.slice(*FIELDS)
      return unless options[:chat_id] == task.chat_id && options[:message_id] == p['origin_message_id']
      user = User.find_by(uid: options[:requester_uid])
      chat = Chat.find_by(chat_id: task.chat_id, agent_engine: 'v2')
      return unless user && chat && (chat.authorized || (options[:private_chat] && user.super_admin?))
      message = origin(options)
      return unless message && message.id == p['original_row'] && message.edited_at.as_json == p['edited_at']
      return unless user.role == p['role']

      options.merge(user: user)
    end

    def restore(options, task, api)
      refs = options.fetch(:video_references, {}).transform_keys(&:to_i).transform_values(&:symbolize_keys)
      options[:video_references] = refs
      %i[image visual_preview audio].each { |key| options[key] = options[key].symbolize_keys if options[key] }
      options[:audio][:source] = options[:audio][:source].to_sym if options.dig(:audio, :source)
      options[:visual_preview][:kind] = options[:visual_preview][:kind].to_sym if options.dig(:visual_preview, :kind)
      if (file_id = refs.dig(options[:photo_source_message_id], :image_file_id))
        options[:image] = TelegramFile.download_image(api, file_id, chat_id: task.chat_id)
        return unless options[:image]
      end
      options.merge(api: api, knowledge: '', radio: Radio.new,
                    persist_deferred_intents: false, wakeup: task)
    end
  end
end
