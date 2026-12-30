require_relative '../chat_context'
require_relative '../telegram_reply_progress'

module Commands
  module GptHelpers
    include ChatContext

    private

    def requester_uid
      return if message.try(:sender_chat)

      message.try(:from)&.id
    end

    def with_reply_progress(forum_chat:, turn: nil)
      progress = TelegramReplyProgress.for(api: bot&.api, message: message, forum_chat: forum_chat, turn: turn)
      return yield nil unless progress

      progress.track { yield progress }
    end

    # Convenience wrappers that pass chat_id from command context
    def get_chat_context(topic_scoped: AudioAttachment.forum?(message))
      # Telegram also assigns message_thread_id to reply roots in ordinary
      # supergroups. Only a confirmed forum chat turns it into a topic scope.
      thread_id = message.message_thread_id if topic_scoped
      super(chat_id, thread_id: thread_id, forum_chat: topic_scoped, through_message_id: message.message_id, include_reactions: true)
    end

    def get_relevant_knowledge(query, **options)
      initial = super(query, chat_id, **options)
      return initial unless defined?(HindsightMemory) && HindsightMemory.enabled?(chat_id)

      HindsightMemory.augment(query, chat_id, initial)
    end
  end
end
