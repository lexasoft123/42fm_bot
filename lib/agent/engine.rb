module Agent
  # The choice belongs to the turn. Never redispatch on error or a mid-turn switch.
  def self.engine_for(chat_id)
    return Runner unless Chat.where(chat_id: chat_id).pick(:agent_engine) == 'v2'

    require_relative '../agent_v2'
    AgentV2::Engine
  end
end
