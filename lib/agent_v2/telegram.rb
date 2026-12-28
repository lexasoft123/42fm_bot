require_relative '../agent_v2'

module AgentV2
  module Telegram
    module_function

    def run(ctx, text:, history:, image:, reply_id:, progress:)
      message = ctx.message
      forum = AudioAttachment.forum?(message)
      sender = message.from unless message.try(:sender_chat)
      actor = sender.id if sender && !sender.try(:is_bot) && sender.id == ctx.user&.uid
      scope = Scope.new(chat_id: ctx.chat_id, forum: forum, topic: (message.message_thread_id if forum),
                        actor: actor, message_id: message.message_id, reply_id: reply_id)
      result = cancel(ctx, scope, progress)
      return result if result

      rows = history.is_a?(String) ? JSON.parse(history) : history
      reply = Engine.new(scope: scope, radio: ctx.radio, progress: progress).run(text: text, history: rows, image: image)
      CommandResult.text(reply, reply_to_message_id: scope.message_id, reply_progress: progress)
    end

    # Only the unmodified Telegram request can authorize this operation. No model capability.
    def cancel(ctx, scope, progress)
      original = (ctx.message.text || ctx.message.caption).to_s
      number = original[/(\d{1,19})[!.]*\s*\z/, 1]
      return unless number && scope.actor && !ctx.message.try(:forward_origin)
      tool = Agent::ToolRegistry.find('cancel_task')
      return unless tool && tool.effect == :write && !tool.admin_only

      context = { chat_id: scope.chat_id, forum_thread_id: scope.topic, user: ctx.user,
                  original_request_text: original, user_initiated: true }
      id = number.to_i
      return unless id <= 2**63 - 1 && Agent::CancelTaskAuthorization.authorized?(context, id)

      progress&.checkpoint!
      if progress && !progress.finish_corrections.empty?
        return CommandResult.text('Отмена приостановлена. Повтори команду с нужным номером.', reply_to_message_id: scope.message_id)
      end

      outcome = tool.handler.call({ 'task_id' => id }, context)
      if outcome.is_a?(Agent::ToolResult)
        return CommandResult.none if ctx.bot&.api && TelegramJobStatus.sync_task(id, ctx.bot.api) == :synced
        outcome = outcome.user_text
      end
      CommandResult.text(outcome, reply_to_message_id: scope.message_id, reply_progress: progress)
    end
  end
end
