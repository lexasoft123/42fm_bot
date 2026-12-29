class GeneralizePaidRetries < ActiveRecord::Migration[7.2]
  def change
    remove_index :background_tasks, :image_retry_key, where: 'image_retry_key IS NOT NULL'
    # Native SQLite rename avoids copying historical media payloads.
    reversible do |dir|
      dir.up { execute 'ALTER TABLE background_tasks RENAME COLUMN image_retry_key TO paid_retry_key' }
      dir.down { execute 'ALTER TABLE background_tasks RENAME COLUMN paid_retry_key TO image_retry_key' }
    end
    add_index :background_tasks, :paid_retry_key, where: 'paid_retry_key IS NOT NULL'
    add_column :background_tasks, :rate_limit_at, :datetime
  end
end
