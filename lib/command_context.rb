CommandContext = Struct.new(
  :bot,
  :message,
  :user,
  :chat_id,
  :radio,
  :reply_master,
  :cmd,
  :bot_mention,
  :agent_engine,
  keyword_init: true
) do
  def harness?(engine = agent_engine)
    defined?(AgentV2::Harness) && engine == AgentV2::Harness
  end

  def direct_request?
    AgentV2::Telegram.verified_sender?(self) && !message.try(:forward_origin)
  end
end
