class AddAgentEngineToChats < ActiveRecord::Migration[7.2]
  def change
    add_column :chats, :agent_engine, :string, null: false, default: 'legacy'
  end
end
