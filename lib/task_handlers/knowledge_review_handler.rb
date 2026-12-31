require_relative '../telegram_reply_receipts'

# The only path that deletes knowledge facts. Builds candidate clusters, hands
# each to the LLM judge, applies whatever survives validation and the daily
# budget, then re-enqueues itself while candidates remain.
class KnowledgeReviewHandler
  def call(task, api)
    chat_id = task.chat_id
    params  = task.params_hash
    # A previous worker may have sent the notification before it stopped.
    # Never repeat either the review or an ambiguous Telegram send.
    if task.lifecycle_phase == 'delivering'
      task.mark_done!(task.result_hash)
      return :done
    end
    stats   = KnowledgeBase.review!(chat_id: chat_id, dry_run: params['dry_run'] == true)
    LOGGER.info "[chat=#{chat_id}] #{self.class.name} task #{task.id}: #{stats}"
    if params['notify']
      task.update!(result: stats.to_json, lifecycle_phase: 'delivering', delivery_status: 'pending')
      delivered = notify(api, chat_id, stats)
    end
    task.mark_done!(stats, delivery_status: delivered ? 'delivered' : 'unknown')
    :done
  rescue => e
    # Rescue and mark_failed! here rather than raising: TaskRunner's failure
    # path posts "Ошибка: ..." into the chat, and nobody should see an error
    # about maintenance they didn't ask for.
    task.mark_failed!(e.message)
    LOGGER.error "[chat=#{task.chat_id}] #{self.class.name} task #{task.id}: #{e.class}: #{e.message}"
    :failed
  end

  private

  def notify(api, chat_id, stats)
    text = if stats[:merged].zero? && stats[:deleted].zero?
      "Проверил базу знаний: дублей не нашёл (кластеров разобрано: #{stats[:chunks]})."
    else
      "Ревизия базы знаний: объединил #{stats[:merged]}, удалил #{stats[:deleted]}, " \
      "всего убрано #{stats[:removed]} фактов."
    end
    resp = api.sendMessage(chat_id: chat_id, text: text)
    id = TelegramReplyReceipts.message_id(resp)
    return false unless id.is_a?(Integer) && id.positive?

    Message.persist_bot_reply(chat_id: chat_id, body: text, response: resp)&.persisted?
  rescue => e
    LOGGER.warn "[chat=#{chat_id}] #{self.class.name}: failed to notify: #{e.class}"
    false
  end
end

TaskRunner.register('knowledge_review', KnowledgeReviewHandler)
# Legacy task type: drains any `knowledge_compact` rows still pending from
# before the two pipelines were collapsed into one.
TaskRunner.register('knowledge_compact', KnowledgeReviewHandler)
