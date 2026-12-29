class ScheduleAgentWakeups < ActiveRecord::Migration[7.2]
  def change
    add_column :background_tasks, :run_at, :datetime
    add_column :background_tasks, :image_retry_key, :string
    add_index :background_tasks, [:chat_id, :external_id], unique: true,
              where: "task_type = 'agent_wakeup'", name: 'one_wakeup_per_origin'
    add_index :background_tasks, :image_retry_key, where: 'image_retry_key IS NOT NULL'
  end
end
