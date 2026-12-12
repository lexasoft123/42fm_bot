class AddTelegramJobStatusMessages < ActiveRecord::Migration[6.0]
  def change
    add_column :background_tasks, :telegram_status_message_id, :integer
    add_column :background_tasks, :telegram_status_version, :string
    add_index :background_tasks, :telegram_status_message_id,
              where: 'telegram_status_message_id > 0', name: 'idx_tasks_telegram_status'
  end
end
