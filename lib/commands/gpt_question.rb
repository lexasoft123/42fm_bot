require_relative '../agent/engine'
require_relative '../hindsight_memory'
require_relative '../audio_attachment'

module Commands
  class GptQuestion < Base
    include GptHelpers

    PATTERN = /^(бот[,]?\s+)(?<text>((почему|зачем|как|когда|что|где|сколько|какой|расскажи|ответь)\s.*)|(.*[?]$))/im

    def match?
      cmd =~ PATTERN
    end

    def execute
      text = cmd.match(PATTERN)[:text]
      forum = AudioAttachment.forum?(message)
      engine = Agent.engine_for(chat_id)
      v2 = engine != Agent::Runner
      with_reply_progress(forum_chat: forum) do |progress|
        runner = engine.new(
          excluded_tools: v2 ? AgentV2::Telegram.excluded_tools(@ctx) : [],
          text: text, original_request_text: message.text || message.try(:caption), context: get_chat_context,
          knowledge: v2 || HindsightMemory.fact_search?(chat_id) ? '' : get_relevant_knowledge(text),
          radio: radio, chat_id: chat_id, user: user, requester_uid: requester_uid, api: bot&.api,
          message_id: message.message_id, forum_chat: forum, forum_thread_id: (message.message_thread_id if forum),
          progress: progress, telegram_job_status: { thread_id: TelegramReplyControls.topic(message) }
        )
        reply = runner.run
        reply = runner.telegram_answer(reply) if runner.respond_to?(:telegram_answer)
        CommandResult.text(reply.present? ? "@#{user.name} #{reply}" : '', reply_progress: progress)
      end
    end
  end
end
