class AddMessageReactions < ActiveRecord::Migration[7.2]
  def change
    create_table :message_reactions do |t|
      t.references :message, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.string :actor_key, null: false
      t.json :actor_data
      t.json :reaction_types
      t.integer :event_date, null: false
      t.bigint :telegram_update_id, null: false, default: 0

      t.index [:message_id, :actor_key], unique: true
    end
  end
end
