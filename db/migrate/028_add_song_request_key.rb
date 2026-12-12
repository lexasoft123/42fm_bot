class AddSongRequestKey < ActiveRecord::Migration[7.2]
  def change
    add_column :background_tasks, :song_request_key, :string
    add_index :background_tasks, [:chat_id, :song_request_key], unique: true,
              where: 'song_request_key IS NOT NULL', name: 'idx_tasks_unique_song_request'
  end
end
