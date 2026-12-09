class AddTombstonedAtAndRemovalReasonToPlanSnapshots < ActiveRecord::Migration[8.1]
  def change
    add_column :plan_snapshots, :tombstoned_at, :datetime
    add_column :plan_snapshots, :removal_reason, :integer
  end
end
