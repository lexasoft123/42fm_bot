module Agent
  # The choice belongs to the turn. Never redispatch on error or a mid-turn switch.
  def self.engine_for(chat_id)
    case Chat.where(chat_id: chat_id).pick(:agent_engine)
    when 'harness'
      require_relative '../agent_v2/harness'
      AgentV2::Harness
    when 'v2'
      require_relative '../agent_v2'
      AgentV2::Engine
    else
      Runner
    end
  end
end
