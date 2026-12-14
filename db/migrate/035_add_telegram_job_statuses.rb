class AddTelegramJobStatuses < ActiveRecord::Migration[7.2]
  def change
    create_table :telegram_job_statuses do |t|
      t.bigint :chat_id, null: false
      t.bigint :origin_message_id, null: false
      t.bigint :message_thread_id
      t.bigint :message_id
      t.text :activity
      t.boolean :rich, null: false, default: false
      t.boolean :ready, null: false, default: false
      t.boolean :closed, null: false, default: false
      t.boolean :uneditable, null: false, default: false
      t.datetime :retry_at
      t.timestamps
      t.index [:chat_id, :origin_message_id], unique: true, name: 'idx_telegram_job_status_origin'
      t.index [:ready, :closed, :updated_at], name: 'idx_telegram_job_status_open'
    end
    add_reference :background_tasks, :telegram_job_status, foreign_key: true
  end
end
