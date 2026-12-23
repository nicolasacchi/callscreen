# A private SQLite file with the current tables and at least one row in every
# table, for migrations run against data. The suite's own database is untouched,
# and foreign keys are enforced as in production.
module ScratchDatabase
  TABLES = %w[tenants phrases tags contacts rules calls audit_logs
              tenant_phrases contact_phrases contact_tags phrase_tags].freeze

  def setup
    super
    @scratch_path = Rails.root.join("tmp", "migration_#{SecureRandom.hex(8)}.sqlite3")
    @db = ActiveRecord::ConnectionAdapters::SQLite3Adapter.new(adapter: "sqlite3", database: @scratch_path.to_s)
    copy_tables
    fill_tables
    assert_equal 1, @db.select_value("PRAGMA foreign_keys")
  end

  def teardown
    @db&.disconnect!
    FileUtils.rm_f(Dir.glob("#{@scratch_path}*"))
    super
  end

  private

  # As Migrator does: inside a transaction, where foreign keys cannot be
  # switched off.
  def run_migration(migration_class, direction)
    @db.transaction do
      ActiveRecord::Migration.suppress_messages { migration_class.new.exec_migration(@db, direction) }
    end
  end

  def row_counts
    TABLES.index_with { |table| @db.select_value("SELECT COUNT(*) FROM #{table}") }
  end

  def copy_tables
    ActiveRecord::Base.connection.select_values(<<~SQL).each { |ddl| @db.execute(ddl) }
      SELECT sql FROM sqlite_master
      WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' ORDER BY type = 'index'
    SQL
  end

  def fill_tables
    now = "'2026-01-01 00:00:00'"
    insert = lambda do |table, values|
      values = values.merge(created_at: now, updated_at: now) unless table == "audit_logs"
      @db.execute("INSERT INTO #{table} (#{values.keys.join(', ')}) VALUES (#{values.values.join(', ')})")
    end
    [ 1, 2 ].each do |id|
      insert.call("tenants", id: id, email: "'t#{id}@example.test'", slug: "'t#{id}'")
      insert.call("phrases", id: id, tenant_id: id, slug: "'p#{id}'", label: "'p'")
      insert.call("tags", id: id, tenant_id: id, name: "'family'")
      insert.call("contacts", id: id, tenant_id: id, phone: "'+393331111111'")
      insert.call("rules", tenant_id: id, rule_type: 0, action: 1, value: "'+44'")
      insert.call("calls", tenant_id: id, contact_id: id)
      insert.call("audit_logs", tenant_id: id, actor_id: id, action: "'x'", subject_type: "'Contact'", subject_id: id, created_at: now)
      insert.call("tenant_phrases", tenant_id: id, phrase_id: id)
      insert.call("contact_phrases", contact_id: id, phrase_id: id)
      insert.call("contact_tags", contact_id: id, tag_id: id)
      insert.call("phrase_tags", phrase_id: id, tag_id: id)
    end
  end
end
