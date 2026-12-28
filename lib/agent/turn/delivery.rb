module Agent
  class Turn
    private

    def queued_job_acknowledgement?(clause, job_ids)
      text = clause.strip.gsub(/\A[*_`]+|[*_`]+\z/, '')
      id = explicit_task_id(text)
      return false if id && !job_ids.include?(id)

      text.match?(/\A(?:задач|картинк|изображени|видео|трек|генераци|песн|кав[её]р|поиск|ревизи)\p{L}*(?:\s+[^,;]+)?\s+в очеред\p{L}*[.!?]*\z/i) ||
        text.match?(/\A(?:поставил[аи]? в очередь|пришлю ответ отдельно)(?:\s*\(задача #\d+\))?[.!?]*\z/i)
    end

    def prepare_telegram_job_status(thread_id)
      @shared_job_status ||= TelegramJobStatus.prepare(@chat_id, @message_id, thread_id).tap do
        live = @progress.live_reply if @progress.respond_to?(:live_reply)
        if live&.message_id
          TelegramJobStatus.remember_preview(@chat_id, @message_id, live.message_id, live.last_status)
        end
      end
    end

    def sanitize_telegram_identity_links(text)
      trusted = []
      usernames = {}
      memory_reply = @fact_search_rounds.positive? || (@local_chat_lookup && HindsightMemory.fact_search?(@chat_id))
      usernames[@user.uid.to_i] = @user.name if memory_reply && @user_initiated && @user
      trusted << @user.uid.to_i if @user_initiated && @user&.uid.to_i.positive?
      begin
        rows = @context.is_a?(String) ? JSON.parse(@context) : @context
        Array(rows).each do |row|
          next unless row.is_a?(Hash)
          who = row['who'] || row[:who]
          uid = who.is_a?(Hash) && (who['uid'] || who[:uid])
          next unless uid.is_a?(Integer) && uid.positive?
          trusted << uid
          usernames[uid] = who['username'] || who[:username]
        end
      rescue JSON::ParserError
        # An invalid context cannot authorize any additional identities.
      end
      label_allowed = lambda do |target, label|
        next false unless target.match?(/\A[1-9]\d*\z/) && trusted.include?(target.to_i)
        next true unless memory_reply
        username = usernames[target.to_i]
        username.present? && username.to_s.casecmp?(label.delete_prefix('@'))
      end
      text = text.gsub(/\[([^\]]+)\]\(<?tg:\/\/user\?id=([^)>\s]*)(?:>)?\)/i) do
        label, target = Regexp.last_match(1), Regexp.last_match(2)
        label_allowed.call(target, label) ? Regexp.last_match(0) : label
      end.gsub(/<a\s+href=["']tg:\/\/user\?id=([^"']*)["']\s*>(.*?)<\/a>/im) do
        target, label = Regexp.last_match(1), Regexp.last_match(2)
        label_allowed.call(target, label) ? Regexp.last_match(0) : label
      end
      text.gsub(/<?tg:\/\/user\?id=([^\s)>"']*)>?/i) do
        target = Regexp.last_match(1)
        whole = Regexp.last_match(0)
        target.match?(/\A[1-9]\d*\z/) && trusted.include?(target.to_i) ? whole : ''
      end
    end
  end
end
