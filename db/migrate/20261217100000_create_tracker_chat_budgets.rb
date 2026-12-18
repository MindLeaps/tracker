class CreateTrackerChatBudgets < ActiveRecord::Migration[7.2]
  def change
    create_table :tracker_chat_budgets do |t|
      t.date :month, null: false
      t.bigint :used_microusd, null: false, default: 0
      t.index :month, unique: true
      t.check_constraint 'used_microusd >= 0', name: 'tracker_chat_budgets_nonnegative'
    end
  end
end
