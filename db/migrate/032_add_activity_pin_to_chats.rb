class AddActivityPinToChats < ActiveRecord::Migration[7.0]
  def change
    add_column :chats, :activity_pin_message_id, :bigint
    add_column :chats, :activity_pin_thread_id, :bigint
  end
end
