class AddImageReferenceKey < ActiveRecord::Migration[7.2]
  def change
    add_column :background_tasks, :image_reference_key, :string
    add_index :background_tasks, %i[chat_id image_reference_key], unique: true,
              where: 'image_reference_key IS NOT NULL', name: 'idx_tasks_unique_image_reference'
  end
end
