class EnableAgentV2 < ActiveRecord::Migration[7.2]
  def up
    change_column_default :chats, :agent_engine, from: 'legacy', to: 'v2'
    execute "UPDATE chats SET agent_engine = 'v2' WHERE agent_engine = 'legacy'"
  end

  def down
    # Leave explicit per-chat choices intact on rollback.
    change_column_default :chats, :agent_engine, from: 'v2', to: 'legacy'
  end
end
