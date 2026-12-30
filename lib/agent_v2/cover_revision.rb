module AgentV2
  # The user or the delivered clip selects the source. Never accept a model-supplied URL or job ID.
  class CoverRevision
    attr_reader :job, :feedback, :confirmation_id
    OFFER = 'Переделать кавер #%d с исходной записи с учётом этих замечаний? Ответь «запускай».'.freeze
    REPLACEABLE = %w[title lyrics topic instrumental vocal_gender negative_tags].freeze
    REQUEST = /\A(?:бот[,!]?\s+)?(?:(?:давай|пожалуйста|please)[, ]+)?(?:переделай|сделай|измени|переиграй|перезапиши|запиши|запусти|сгенерируй|повтори|добавь|убери|усложни|упрости|попробуй|доработай|переработай|замени|revise|redo|remake|make|change|add|remove|try|generate)\b/i

    # A Telegram reply selects an asset, never a new operation.
    CONTROL = /\A\/cover ([1-9]\d{0,17})\z/
    def self.for_reply(options, feedback_id: nil)
      return if options.dig(:audio, :source) == :message
      text = options.fetch(:text).strip
      reply = options[:reply_to_message_id]
      rows = Message.where(chat_id: options[:chat_id]).where('message_id < ?', options[:message_id])
      if options[:forum_chat] || options[:private_chat] || options[:forum_thread_id]
        rows = rows.where(message_thread_id: options[:forum_thread_id])
      end
      if feedback_id
        feedback = rows.where('created_at >= ?', 30.minutes.ago).find_by(
          role: 'user', message_id: feedback_id, user_uid: options[:requester_uid],
          forwarded: [nil, false], edited_at: nil)
        return unless feedback && (!reply || reply == feedback.reply_to_message_id)
        reply, text = feedback.reply_to_message_id, feedback.body
      end
      return unless reply
      target = rows.find_by(role: 'bot', message_id: reply)
      return unless target && !target.forwarded
      resolve(options.merge(reply_to_message_id: reply), rows, target, text, nil, feedback&.message_id)
    end

    def self.lookup(options)
      return unless options && options[:audio]&.dig(:source) != :message
      text = options[:text].to_s.strip
      return if text.match?(%r{https?://}i)
      reply = options[:reply_to_message_id]
      numbers = text.scan(/#(\d+)/).flatten.uniq
      return if numbers.size > 1 || (!reply && numbers.empty? && !options[:private_chat])

      chat = options[:chat_id]
      uid = options[:requester_uid]
      topic = options[:forum_thread_id]
      rows = Message.where(chat_id: chat).where('message_id < ?', options[:message_id])
      rows = rows.where(message_thread_id: topic) if options[:forum_chat] || topic
      number = numbers.first
      target = if reply
        rows.find_by(message_id: reply)
      elsif !number
        rows.order(message_id: :desc).first
      end
      if Agent::SongRevision::CONFIRM.match?(text)
        return unless target&.role == 'bot'
        number = target.body.to_s[/#(\d+)/, 1]
        return unless number && target.body == OFFER % number.to_i

        comment = rows.find_by(role: 'user', user_uid: uid, message_id: target.reply_to_message_id)
        return unless comment && !comment.forwarded && !comment.edited_at && comment.message_id < target.message_id
        text = comment.body.to_s
        confirmation_id = comment.message_id
        target = comment.reply_to_message_id && rows.find_by(role: 'bot', message_id: comment.reply_to_message_id)
      elsif !reply && !number && text.match?(/\b(?:последний кавер|last cover)\b/i)
        target = rows.where(role: 'bot').where.not(bg_task_external_id: [nil, '']).order(message_id: :desc).first
      end

      resolve(options, rows, target, text, number, confirmation_id)
    end

    def self.resolve(options, rows, target, text, number, confirmation_id)
      chat, uid, topic, reply = options.values_at(:chat_id, :requester_uid, :forum_thread_id, :reply_to_message_id)
      jobs = BackgroundTask.where(chat_id: chat, task_type: 'suno_cover_audio', status: 'done')
      if number
        return unless number.to_i.between?(1, 2**63 - 1)
        jobs = jobs.where(id: number.to_i)
      end
      # Suno delivers lyrics as a reply to the first audio clip.
      if target&.role == 'bot' && target.bg_task_external_id.blank? && target.reply_to_message_id
        target = rows.find_by(role: 'bot', message_id: target.reply_to_message_id) || target
      end
      if target&.role == 'bot' && target.bg_task_external_id.present?
        jobs = jobs.where(external_id: target.bg_task_external_id)
      elsif reply && (!confirmation_id || options[:engine] == 'harness')
        origin = target&.role == 'bot' ? target.reply_to_message_id : target&.message_id
        return unless origin
        jobs = BackgroundTask.agent_media_for_message(chat, origin).merge(jobs)
      elsif !number
        return
      end
      matches = jobs.limit(2).to_a
      return unless matches.one?
      job = matches.first
      previous = job.params_hash
      return unless previous['user_uid'] == uid && previous['forum_thread_id'] == topic
      return unless previous['upload_file_id'].present? || previous['upload_url'].present?
      return unless Wakeup.origin(options)

      new(job, text, confirmation_id, rows, target&.message_id)
    end

    def initialize(job, feedback, confirmation_id, rows, clip_id)
      @job = job
      @feedback = feedback
      @confirmation_id = confirmation_id
      @previous = job.params_hash.dup
      clips = job.result_hash
      index = @previous['delivery_receipt']&.index { |item| item['message_id'] == clip_id } if clip_id
      clips = clips.rotate(index) if index && clips.is_a?(Array)
      @previous['lyrics'] = SunoClient.lyrics_for(@previous, clips)
      @previous['topic'] ||= @previous['prompt']
      @rows = rows
    end

    def declined?
      feedback.match?(/\b(?:ничего\s+не|не\s+(?:запускай|генерируй|создавай|делай|переделывай|перезаписывай)|(?:не\s+(?:хочу|надо|нужно)|don't|do not)\s+(?:переделывать|менять|запускать|генерировать|кавер|redo|remake|generate|start))\b/i)
    end

    def requested?
      !declined? && (confirmation_id || (feedback.match?(REQUEST) && !feedback.include?('?')))
    end

    def offer
      declined? ? 'Ничего не запускаю.' : OFFER % job.id
    end

    def requirements
      return @previous['cover_requirements'] if @previous['cover_requirements'].present?
      return [] unless @previous['origin_message_id']

      @rows.where(message_id: @previous['origin_message_id'], user_uid: @previous['user_uid'], role: 'user').pluck(:body).compact
    end

    def brief
      instructions = requirements.map { |text| text.gsub(%r{https?://\S+}i, '[ссылка]') }
      @previous.slice('style', *REPLACEABLE).merge('requirements' => instructions, 'feedback' => feedback)
    end

    def arguments(input)
      changes = Array(input['replace_fields'])
      args = input.except('upload_url', 'retry_of_task_id', 'replace_fields')
      (REPLACEABLE - changes).each { |key| args[key] = @previous[key] }
      args['lyrics'] = '' if args['instrumental'] || (changes.include?('topic') && !changes.include?('lyrics'))
      args
    end
  end
end
