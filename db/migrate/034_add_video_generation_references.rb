class AddVideoGenerationReferences < ActiveRecord::Migration[7.2]
  def change
    add_column :messages, :attachment_video_file_id, :string
    add_column :messages, :attachment_video_file_size, :integer
    add_column :background_tasks, :video_request_key, :string
    add_index :background_tasks, %i[chat_id video_request_key], unique: true,
              where: 'video_request_key IS NOT NULL', name: 'idx_tasks_unique_video_request'
  end
end
