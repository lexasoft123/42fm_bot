module AgentV2
  module Telegram
    module_function

    def verified_sender?(ctx)
      sender = ctx.message.from unless ctx.message.try(:sender_chat)
      sender && !sender.try(:is_bot) && sender.id.to_i.positive? && sender.id == ctx.user&.uid
    end

    def excluded_tools(ctx)
      return ctx.message.try(:forward_origin) ? ['schedule_wakeup'] : [] if verified_sender?(ctx)

      # External reads can also send Telegram media.
      Agent::ToolRegistry.tools.reject { |tool| !tool.admin_only && tool.effect == :read }.map(&:name) + ['schedule_wakeup']
    end

    def cancel(ctx, progress)
      message = ctx.message
      forum = AudioAttachment.forum?(message)
      topic = message.message_thread_id if forum
      original = (ctx.message.text || ctx.message.caption).to_s
      number = original[/(\d{1,19})[!.]*\s*\z/, 1]
      return unless number && verified_sender?(ctx) && !ctx.message.try(:forward_origin)
      tool = Agent::ToolRegistry.find('cancel_task')
      return unless tool && tool.effect == :write && !tool.admin_only

      context = { chat_id: ctx.chat_id, forum_thread_id: topic, user: ctx.user,
                  original_request_text: original, user_initiated: true }
      id = number.to_i
      return unless id <= 2**63 - 1 && Agent::CancelTaskAuthorization.authorized?(context, id)

      progress&.checkpoint!
      if progress && !progress.finish_corrections.empty?
        return CommandResult.text('Отмена приостановлена. Повтори команду с нужным номером.', reply_to_message_id: message.message_id)
      end

      outcome = tool.handler.call({ 'task_id' => id }, context)
      if outcome.is_a?(Agent::ToolResult)
        return CommandResult.none if ctx.bot&.api && TelegramJobStatus.sync_task(id, ctx.bot.api) == :synced
        outcome = outcome.user_text
      end
      CommandResult.text(outcome, reply_to_message_id: message.message_id, reply_progress: progress)
    end
  end
end
