module AgentV2
  # The model supplies a time and a note, never the identity, request or permissions.
  module Wakeup
    NAME = 'schedule_wakeup'.freeze
    TYPE = 'agent_wakeup'.freeze
    FIELDS = %i[text original_request_text memory_question context chat_id message_id requester_uid
                reply_to_message_id forum_chat forum_thread_id private_chat photo_source_present
                photo_source_message_id audio video_references visual_preview image excluded_tools
                local_chat_lookup public_nickname_search engine].freeze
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
      scope = scope.where(message_thread_id: options[:forum_thread_id]) if options[:forum_chat] || options[:forum_thread_id] || (options[:private_chat] && options[:engine] == 'harness')
      message = scope.first
      if options[:original_request_text].present? && message&.body != options[:original_request_text]
        # A DM pending-audio follow-up carries the prior command on a captionless upload.
        audio = options[:audio]&.symbolize_keys
        return unless options[:private_chat] && message&.body == '[аудио]' &&
          audio && audio[:source].to_s == 'message' && audio[:file_id].present? && audio[:file_id] == message.attachment_file_id
      end

      message
    end

    def schedule(options, input)
      request = options.slice(*FIELDS)
      message = origin(request)
      return unless message && input['reason'].strip.present?
      if request.dig(:video_references, request[:photo_source_message_id], :image_file_id)
        request.delete(:image)
      end
      chat_id = request.fetch(:chat_id)
      id = request.fetch(:message_id)
      params = { event_type: TYPE, request: request, reason: input['reason'].strip,
                 engine: options[:engine], role: options[:user].role, original_row: message.id, edited_at: message.edited_at,
                 request_date: message.created_at.getlocal.to_date.iso8601,
                 forum_thread_id: request[:forum_thread_id], origin_message_id: id }
      BackgroundTask.create!(task_type: TYPE, chat_id: chat_id, external_id: "wake:#{id}",
        run_at: Time.now + input.fetch('delay_seconds'), max_attempts: 4, params: params.to_json)
    rescue ActiveRecord::RecordNotUnique
      BackgroundTask.find_by(chat_id: chat_id, task_type: TYPE, external_id: "wake:#{id}", status: 'pending')
    end

    def authorized_request(task)
      p = task.params_hash
      authorize(task.chat_id, p.fetch('request').symbolize_keys.slice(*FIELDS), p)
    end

    def authorize(chat_id, options, p)
      return unless options[:chat_id] == chat_id && options[:message_id] == p['origin_message_id']
      user = User.find_by(uid: options[:requester_uid])
      chat = Chat.find_by(chat_id: chat_id, agent_engine: p['engine'] || 'v2')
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
