class DropPhraseRotationVariantsFromTenants < ActiveRecord::Migration[8.1]
  # The CSV-based phrase-rotation-variant feature was superseded by
  # PhrasePoolResolver pools (tenant_phrases) and had no production readers
  # left — only the profile form checkbox and its own model methods.
  # `phrase_rotation_index` stays: it is the tenant-level pool cursor used
  # by PhrasePoolResolver tiers 3/6.
  #
  # Not `remove_column`: on SQLite that copies `tenants`, drops the original and
  # recreates it. Foreign keys cannot be switched off inside the migration's
  # transaction, so the drop cascades and empties tenant_phrases.
  def up
    execute "ALTER TABLE tenants DROP COLUMN phrase_rotation_enabled"
    execute "ALTER TABLE tenants DROP COLUMN phrase_rotation_variants"
  end

  def down
    add_column :tenants, :phrase_rotation_enabled,  :boolean, null: false, default: false
    add_column :tenants, :phrase_rotation_variants, :string # comma-separated variant slugs
  end
end
