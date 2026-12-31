module Commands
  class TaskQueue < Base
    PATTERN = /^бо[тй][,]?\s+(?:задачи|очередь|таски|tasks)/i

    STATUS_EMOJI = { 'pending' => '⏳', 'done' => '✅', 'failed' => '❌', 'cancelled' => '🚫' }.freeze
    PHASE_LABELS = {
      'queued' => 'в очереди', 'processing' => 'выполняется', 'retrying' => 'повтор',
      'delivering' => 'отправляется', 'persisting_delivery' => 'сохраняет доставку',
      'completed' => 'завершена', 'failed' => 'ошибка', 'cancelled' => 'отменена'
    }.freeze
    DELIVERY_LABELS = {
      'unknown' => 'доставка неизвестна', 'pending' => 'доставка ожидается',
      'delivered' => 'доставлено', 'failed' => 'доставка не удалась'
    }.freeze

    def match?
      cmd =~ PATTERN
    end

    def execute
      scope = visible_tasks
      tasks = scope
        .order(created_at: :desc, id: :desc)
        .limit(10)

      return CommandResult.text("Задач нет") if tasks.empty?

      lines = tasks.map { |t| format_task(t) }
      pending = scope.where(status: 'pending').count

      header = pending > 0 ? "📋 **Очередь задач** (активных: #{pending})" : "📋 **Последние задачи**"
      CommandResult.text("#{header}\n\n#{lines.join("\n")}")
    end

    private

    def visible_tasks
      scope = BackgroundTask.where(chat_id: chat_id)
      return scope unless @ctx.harness?

      topic = TelegramReplyControls.topic(message)
      scope.where(<<~SQL, user.uid, user.uid, topic)
        CASE WHEN json_valid(params) THEN
          CASE WHEN json_type(params, '$.origin_user_id') IS NULL
            THEN json_type(params, '$.user_uid') = 'integer' AND json_extract(params, '$.user_uid') IS ?
            ELSE json_type(params, '$.origin_user_id') = 'integer' AND json_extract(params, '$.origin_user_id') IS ?
          END AND
          COALESCE(json_type(params, '$.forum_thread_id'), 'null') IN ('integer', 'null') AND
          json_extract(params, '$.forum_thread_id') IS ?
        ELSE 0 END
      SQL
    end

    def format_task(t)
      emoji = STATUS_EMOJI[t.status] || '❓'
      p = t.params_hash
      desc = p['request'].to_s
      desc = [p['genre'], p['artist'], p['topic']].compact.reject(&:empty?).join(' / ') if desc.empty?
      desc = t.task_type if desc.empty?
      desc = desc[0..60] + '…' if desc.length > 60
      age = time_ago(t.created_at)

      phase = Agent::TaskStatus.normalized_phase(t) if defined?(Agent::TaskStatus)
      phase ||= t.lifecycle_phase.to_s
      delivery = if defined?(Agent::TaskStatus)
        Agent::TaskStatus.normalized_delivery(t, phase: phase)
      else
        t.delivery_status.to_s
      end
      unconfirmed = phase == 'completed' && delivery != 'delivered'
      line = "#{unconfirmed ? '⚠️' : emoji} `##{t.id}` #{desc} — #{age}"
      line += " — #{PHASE_LABELS.fetch(phase, 'состояние неизвестно')}" unless unconfirmed
      line += " · #{DELIVERY_LABELS.fetch(delivery, DELIVERY_LABELS['unknown'])}"
      line += " (#{t.attempts}/#{t.max_attempts})" if t.status == 'pending'
      line
    end

    def time_ago(time)
      diff = (Time.now - time).to_i
      return "#{diff}с" if diff < 60
      return "#{diff / 60}м" if diff < 3600
      return "#{diff / 3600}ч" if diff < 86400
      "#{diff / 86400}д"
    end
  end
end
