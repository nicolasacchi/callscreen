# Keyword rules only block now. An existing "allow" one has no effect but was
# still listed as active. Plain SQL: 1 is Rule's keyword type, 0 the allow action.
class DeactivateKeywordAllowRules < ActiveRecord::Migration[8.1]
  def up
    execute "UPDATE rules SET active = 0 WHERE rule_type = 1 AND action = 0"
  end

  # Which rules were active before is not recorded.
  def down
  end
end
