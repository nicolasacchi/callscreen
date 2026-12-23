# Per-contact call handling, temporary call modes and the voicemail flow.
class AddCallHandling < ActiveRecord::Migration[8.1]
  # Changing a check constraint makes SQLite rebuild the table. Inside a
  # transaction foreign keys cannot be switched off, and the rebuild would run
  # the ON DELETE actions of every table that points here.
  disable_ddl_transaction!

  OLD_STATES = %w[
    initiated answered screening_prompt_playing screening_recording recording transfer_dialing bridged
    hanging_up_after_speak spam_disclose_playing troll_playing done
  ].freeze
  NEW_STATES = (OLD_STATES + %w[voicemail_answering voicemail_prompt_playing]).freeze

  def up
    add_column :tenants, :call_mode, :string, null: false, default: "normal" unless column_exists?(:tenants, :call_mode)
    add_column :tenants, :call_mode_until, :datetime unless column_exists?(:tenants, :call_mode_until)
    add_column :tenants, :quiet_from_hour, :integer unless column_exists?(:tenants, :quiet_from_hour)
    add_column :tenants, :quiet_to_hour, :integer unless column_exists?(:tenants, :quiet_to_hour)

    add_column :calls, :redirect_cause, :integer unless column_exists?(:calls, :redirect_cause)
    add_column :calls, :routing, :text unless column_exists?(:calls, :routing)
    allow_flow_states(NEW_STATES)
  end

  def down
    execute("UPDATE calls SET flow_state = 'done' WHERE flow_state IN ('voicemail_answering', 'voicemail_prompt_playing')")
    allow_flow_states(OLD_STATES)

    # Not remove_column, which rebuilds the table (see
    # DropPhraseRotationVariantsFromTenants).
    execute "ALTER TABLE calls DROP COLUMN routing"
    execute "ALTER TABLE calls DROP COLUMN redirect_cause"
    execute "ALTER TABLE tenants DROP COLUMN quiet_to_hour"
    execute "ALTER TABLE tenants DROP COLUMN quiet_from_hour"
    execute "ALTER TABLE tenants DROP COLUMN call_mode_until"
    execute "ALTER TABLE tenants DROP COLUMN call_mode"
  end

  private

  def allow_flow_states(states)
    list = states.map { |state| "'#{state}'" }.join(", ")
    # if_exists: without a transaction, a run that was cut off here is repeated.
    remove_check_constraint :calls, name: "calls_flow_state_valid", if_exists: true
    add_check_constraint :calls, "flow_state IN (#{list})", name: "calls_flow_state_valid"
  end
end
