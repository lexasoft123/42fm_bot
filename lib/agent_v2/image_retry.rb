require 'digest'

module AgentV2
  # Only an authorized, pre-submit cooldown can issue a paid continuation.
  module ImageRetry
    module_function

    def key(ctx, sources)
      return unless ctx[:user_initiated] && ctx[:message_id].to_i.positive? && ctx[:user]&.uid
      return if ctx[:image_reference_key] || ctx[:reference_images].present?

      if ctx[:adopted_image_origin]
        timer = BackgroundTask.find_by(chat_id: ctx[:chat_id], task_type: 'agent_wakeup',
                                       external_id: "wake:#{ctx[:adopted_image_origin]}")
        if timer&.image_retry_key
          original = timer.params_hash.fetch('request')
          return timer.image_retry_key if original['requester_uid'] == ctx[:user].uid &&
            original['forum_thread_id'] == ctx[:forum_thread_id] && timer.params_hash['image_sources'] == sources.uniq.sort
        end
      end
      Digest::SHA256.hexdigest([ctx[:chat_id], ctx[:forum_thread_id], ctx[:user].uid,
                                ctx[:request_text].to_s.squish.downcase, sources.uniq.sort].to_json)
    end

    # Take SQLite's writer lock before checking either side of the race.
    def serialized(chat_id)
      BackgroundTask.transaction do
        db = BackgroundTask.connection
        db.execute("UPDATE chats SET updated_at = updated_at WHERE chat_id = #{db.quote(chat_id)}")
        yield
      end
    end

    def timers(key)
      BackgroundTask.where(task_type: 'agent_wakeup', image_retry_key: key)
    end

    def images(key)
      BackgroundTask.where(task_type: 'image_generate', image_retry_key: key)
    end

    def enqueue(ctx, key, &create)
      wake = ctx[:wakeup]
      return create.call unless key || wake
      return unless key && (!wake || wake.image_retry_key == key)

      serialized(ctx[:chat_id]) do
        matching = timers(key)
        if wake
          next unless matching.exists?(id: wake.id, status: 'pending', run_at: nil)
          next unless Wakeup.authorized_request(wake)
          next if BackgroundTask.agent_media_for_message(ctx[:chat_id], ctx[:message_id]).exists?
          next if images(key).where('id > ?', wake.id).exists?
        elsif matching.exists?
          # A manual retry takes over any waiting or in-progress attempt. If
          # the worker already queued it, return that job instead of paying twice.
          last = matching.order(:id).last
          original = BackgroundTask.agent_media_for_message(ctx[:chat_id], ctx[:message_id]).find_by(image_retry_key: key)
          next original if original
          existing = images(key).where('id > ?', last.id).order(id: :desc).first
          next existing if existing && overlapping?(ctx, last, existing)
          matching.where(status: 'pending').update_all(status: 'cancelled', lifecycle_phase: 'cancelled')
        end
        task = create.call
        task.update_columns(image_retry_key: key)
        task
      end
    end

    def overlapping?(ctx, timer, image)
      return true if timer.status == 'pending' || unresolved?(image)

      sent = Message.where(chat_id: ctx[:chat_id], message_id: ctx[:message_id]).pick(:created_at)
      sent && sent <= image.updated_at
    end

    def unresolved?(image)
      image.status == 'pending' || image.result_hash['failure_reason'] == 'submit_outcome_unknown'
    end
  end
end
