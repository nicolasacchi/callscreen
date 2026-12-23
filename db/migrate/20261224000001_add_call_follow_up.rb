# Only new columns: nothing here makes SQLite rebuild a table.
class AddCallFollowUp < ActiveRecord::Migration[8.1]
  def change
    # When the owner was done with the call (see CallFollowUp).
    add_column :calls, :handled_at, :datetime
    # Kept by the owner: its audio and transcripts are not deleted after 30 days.
    add_column :calls, :kept_at, :datetime
    # What Whisper heard, when it was not told the language.
    add_column :calls, :detected_language, :string
    # The hour of the evening reminder of open calls; nil: no reminder.
    add_column :tenants, :follow_up_hour, :integer, default: 19
    add_index :calls, [ :tenant_id, :created_at ], where: "handled_at IS NULL", name: "index_calls_on_open_follow_up"

    reversible do |direction|
      # Nobody wants a reminder of months of old calls.
      direction.up { execute "UPDATE calls SET handled_at = created_at" }
    end
  end
end
