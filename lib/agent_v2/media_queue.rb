require 'digest'
require_relative '../rate_limiter'
require_relative 'wakeup'

module AgentV2
  # Persist the validated job once. Waiting for quota never replays a tool or a model.
  class MediaQueue
    Rejected = Class.new(StandardError)
    MAX_DELAY = 24.hours
    attr_reader :task

    def initialize(options, scope)
      @options = options
      @scope = scope
    end

    def self.serialized(chat_id)
      BackgroundTask.transaction do
        # Take SQLite's writer lock before checking quota and competing submissions.
        db = BackgroundTask.connection
        db.execute("UPDATE chats SET updated_at = updated_at WHERE chat_id = #{db.quote(chat_id)}")
        yield
      end
    end

    def self.service(type)
      RateLimiter::TASK_TYPES.find { |_, types| types.include?(type) }.first
    end

    def self.receipt(task)
      minutes = [((task.run_at - Time.now) / 60).ceil, 1].max
      "Задача ##{task.id} сохранена. Из-за лимита проверю доступность через #{minutes} мин. Повторять запрос не нужно."
    end

    def enqueue(ctx, type, params)
      chat = ctx.fetch(:chat_id)
      service = self.class.service(type)
      role = ctx.fetch(:user).role
      @task = self.class.serialized(chat) do
        if ctx[:harness]
          self.class.validate_song!(@options, params[:source_task_id])
          # Match persisted output slots before any model-dependent cache
          # keys. Replaying a Telegram update cannot repartition a paid job.
          outputs = ctx.fetch(:harness_outputs)
          slot = ctx.fetch(:harness_output)
          previous = BackgroundTask.agent_media_for_message(chat, ctx.fetch(:message_id)).detect do |job|
            saved = job.params_hash
            next false unless saved['harness_tool'] == @scope.first
            raise Rejected unless saved['harness_outputs'] == outputs
            saved['harness_output'] == slot
          end
          next previous if previous

          params.merge!(harness_tool: @scope.first, harness_outputs: outputs, harness_output: slot)
        end
        key = retry_key(ctx, params)
        limited = RateLimiter.exceeded?(chat, service, role: role)
        previous = BackgroundTask.where(chat_id: chat, task_type: type, paid_retry_key: key).order(id: :desc).first
        next previous if previous && duplicate?(previous, ctx, limited)

        extra = { paid_retry_key: key }
        if limited
          self.class.validate_song!(@options, params[:source_task_id]) unless ctx[:harness]
          message = Wakeup.origin(@options)
          raise Rejected unless message
          auth = { 'engine' => @options[:engine], 'request' => @options.slice(:chat_id, :message_id, :requester_uid, :forum_thread_id,
                     :forum_chat, :private_chat, :engine), 'origin_message_id' => message.message_id,
                   'role' => role, 'original_row' => message.id, 'edited_at' => message.edited_at.as_json,
                   'tool' => @scope.first }
          raise Rejected unless Wakeup.authorize(chat, auth['request'], auth)

          if ctx[:harness] && (revision = ctx[:cover_revision]) && @scope.first == 'cover_audio'
            auth['feedback_id'] = revision.confirmation_id
            auth['cover_job_id'] = revision.job.id
          end
          params[:paid_retry] = auth
          extra[:run_at] = self.class.due_at(chat, service, role)
        end
        yield extra
      end
    end

    def self.validate_song!(options, source_id)
      return unless source_id

      songs = BackgroundTask.where(chat_id: options[:chat_id], task_type: SONG_TASK_TYPES,
                                   external_id: source_id, status: 'done')
      if options[:forum_chat] || options[:forum_thread_id] || options[:private_chat]
        songs = songs.where("json_valid(params) AND json_extract(params, '$.forum_thread_id') IS ?", options[:forum_thread_id])
      end
      raise Rejected unless source_id.present? && songs.exists?
    end

    def self.due_at(chat, service, role)
      minutes = RateLimiter.minutes_until_free(chat, service, role: role)
      raise Rejected unless minutes.positive? && minutes.minutes <= MAX_DELAY

      Time.now + minutes * 60
    end

    # Release the same row once, without consuming worker attempts while waiting.
    def self.admit(task)
      serialized(task.chat_id) do
        task.reload
        next false unless task.status == 'pending' && task.lifecycle_phase == 'queued' && task.run_at && task.run_at <= Time.now

        auth = task.params_hash.fetch('paid_retry')
        options = Wakeup.authorize(task.chat_id, auth.fetch('request').symbolize_keys, auth)
        tool = Agent::ToolRegistry.find(auth['tool'])
        service = self.service(task.task_type)
        raise Rejected if Time.now > task.created_at + MAX_DELAY + TaskRunner::POLL_INTERVAL
        raise Rejected unless options && tool&.effect == :paid && (!tool.admin_only || options[:user].role == 'admin')
        validate_song!(options, task.params_hash['source_task_id'])
        if auth['feedback_id']
          feedback = Message.find_by(chat_id: task.chat_id, message_id: auth['feedback_id'],
            user_uid: options[:requester_uid], role: 'user', edited_at: nil, forwarded: [nil, false])
          raise Rejected unless feedback && feedback.body == task.params_hash['cover_requirements']&.last
          if options[:forum_chat] || options[:private_chat] || options[:forum_thread_id]
            raise Rejected unless feedback.message_thread_id == options[:forum_thread_id]
          end
          source = BackgroundTask.find_by(id: auth['cover_job_id'], chat_id: task.chat_id,
            task_type: 'suno_cover_audio', status: 'done')
          raise Rejected unless source && source.params_hash['user_uid'] == options[:requester_uid] &&
            source.params_hash['forum_thread_id'] == options[:forum_thread_id]
        end
        raise Rejected if service == 'video' && !VideoGen.enabled?

        role = options[:user].role
        if RateLimiter.exceeded?(task.chat_id, service, role: role)
          due = due_at(task.chat_id, service, role)
          raise Rejected if due > task.created_at + MAX_DELAY

          task.update!(run_at: due)
          next false
        end
        task.update!(run_at: nil, rate_limit_at: Time.now, lifecycle_phase: 'processing')
        true
      rescue Rejected
        task.update!(status: 'cancelled', lifecycle_phase: 'cancelled')
        false
      end
    end

    private

    def retry_key(ctx, params)
      sources = Array(params[:source_message_ids]) + Array(params[:input_images]).filter_map { |img| img[:source_message_id] }
      if (origin = ctx[:adopted_image_origin])
        prior = BackgroundTask.agent_media_for_message(ctx[:chat_id], origin).where(task_type: 'image_generate').last
        if prior&.paid_retry_key && prior.params_hash['user_uid'] == ctx[:user].uid &&
           prior.params_hash['forum_thread_id'] == ctx[:forum_thread_id]
          old = prior.params_hash
          ids = Array(old['source_message_ids']) + Array(old['input_images']).filter_map { |img| img['source_message_id'] }
          return prior.paid_retry_key if ids == sources
        end
      end
      target = params.slice(:source_task_id, :clip_index, :upload_file_id, :image_file_ids, :video_file_ids,
                            :reference_message_ids, :retry_of_task_id, :revision_of_task_id, :recipient)
      target[:feedback_id] = ctx[:cover_revision].confirmation_id if ctx[:cover_revision]&.confirmation_id
      target[:url] = params[:upload_url] || params[:audio_url] unless params[:upload_file_id]
      Digest::SHA256.hexdigest([ctx[:chat_id], ctx[:forum_thread_id], ctx[:user].uid, @scope,
        ctx[:request_text].to_s.squish.downcase, sources, target].to_json)
    end

    def duplicate?(prior, ctx, limited)
      return true if prior.params_hash['origin_message_id'] == ctx[:message_id]
      if prior.status == 'failed'
        reasons = prior.result_hash.values_at('failure_reason', 'error')
        return true if reasons.intersect?(%w[submit_outcome_unknown video_submit_outcome_unknown])
      end
      return false unless limited || prior.run_at || prior.rate_limit_at
      return true if prior.status == 'pending'

      sent = Message.where(chat_id: ctx[:chat_id], message_id: ctx[:message_id]).pick(:created_at)
      sent && sent <= prior.updated_at
    end
  end
end
