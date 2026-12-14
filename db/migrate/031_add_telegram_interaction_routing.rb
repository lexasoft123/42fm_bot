class AddTelegramInteractionRouting < ActiveRecord::Migration[6.0]
  def change
    add_column :messages, :telegram_mention_seen, :boolean
    add_column :chats, :quiet_hours, :text
  end
end
