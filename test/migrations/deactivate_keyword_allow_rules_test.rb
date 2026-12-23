require "test_helper"
require_relative "scratch_database"
require Rails.root.join("db/migrate/20261222000003_deactivate_keyword_allow_rules")

class DeactivateKeywordAllowRulesTest < ActiveSupport::TestCase
  include ScratchDatabase

  test "only keyword rules that allow are switched off, and going down leaves them so" do
    @db.execute("DELETE FROM rules")
    Rule.rule_types.each_value do |type|
      Rule.actions.each_value do |action|
        @db.execute(<<~SQL)
          INSERT INTO rules (tenant_id, rule_type, action, value, created_at, updated_at)
          VALUES (1, #{type}, #{action}, 'x', '2026-01-01', '2026-01-01')
        SQL
      end
    end

    %i[up down].each do |direction|
      run_migration(DeactivateKeywordAllowRules, direction)
      inactive = @db.select_rows("SELECT rule_type, action FROM rules WHERE active = 0")
      assert_equal [ [ Rule.rule_types[:keyword], Rule.actions[:allow] ] ], inactive
      assert_equal 6, row_counts["rules"]
    end
  end
end
