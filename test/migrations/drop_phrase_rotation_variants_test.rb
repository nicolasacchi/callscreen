require "test_helper"
require_relative "scratch_database"
require Rails.root.join("db/migrate/20260911000000_drop_phrase_rotation_variants_from_tenants")

class DropPhraseRotationVariantsTest < ActiveSupport::TestCase
  include ScratchDatabase

  DROPPED = %w[phrase_rotation_enabled phrase_rotation_variants].freeze

  test "no row is lost, going up or down" do
    before = row_counts
    refute_includes before.values, 0

    run_migration(DropPhraseRotationVariantsFromTenants, :down)
    assert_equal DROPPED, tenant_columns & DROPPED
    assert_equal before, row_counts

    run_migration(DropPhraseRotationVariantsFromTenants, :up)
    assert_empty tenant_columns & DROPPED
    assert_equal before, row_counts
    assert_equal [ 1, 2 ], @db.select_values("SELECT contact_id FROM calls ORDER BY id")
  end

  private

  def tenant_columns
    @db.select_rows("PRAGMA table_info(tenants)").map { |row| row[1] }.sort
  end
end
