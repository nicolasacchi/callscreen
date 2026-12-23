require "test_helper"
require "rake"

class NormalizeNumbersTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("callscreen:normalize_numbers")
    @tenant = tenants(:default)
    @other = tenants(:other)
    # An unrelated outdated field must not keep the numbers from being fixed.
    @tenant.update_columns(mobile_number: "3331234567", forward_back_number: "0041791234567", time_zone: "Nowhere/Land")
    @other.update_columns(dedicated_number: "33612345678")
    @contact = contacts(:regular)
    @contact.update_columns(phone: "333 555 0001")
    @rule = rules(:block_premium)
    @rule.update_columns(value: "+39 02")
    @twin = @tenant.contacts.create!(phone: "+393335550002")
    @colliding = contacts(:vip)
    @colliding.update_columns(phone: "333 555 0002")
    # The same number under another tenant is no collision.
    @other.contacts.create!(phone: "+393335550001")
  end

  test "a dry run lists everything and writes nothing" do
    before = snapshot
    rules(:block_warranty_keyword).update_columns(action: Rule.actions[:allow])
    out = run_task

    assert_equal before, snapshot
    assert_includes out, "Tenant #{@tenant.id} mobile_number: 3331234567 becomes +393331234567"
    assert_includes out, "Tenant #{@tenant.id} will not save"
    assert_includes out, "Tenant #{@other.id} dedicated_number: 33612345678 may lack its country code"
    assert_includes out, "Rule #{rules(:block_warranty_keyword).id} keyword+allow has no effect"
    assert_match(/^COLLISION Contact phone \+393335550002:.*#{@colliding.id} \(333 555 0002\)/, out)
    assert_includes out, "tenant_phrases: #{TenantPhrase.count}"
    assert_includes out, "4 to change, 1 collisions"
  end

  test "a dry run points at a default pool that was in use and is empty now" do
    @tenant.update_columns(phrase_rotation_index: 7)
    @other.update_columns(phrase_rotation_index: 7)
    @other.tenant_phrases.create!(phrase: phrases(:warm))
    warnings = run_task.lines.grep(/WARNING/)
    assert_equal 1, warnings.size
    assert_includes warnings.first, "restore_default_pool SLUG=#{@tenant.slug}"

    @tenant.update_columns(phrase_rotation_index: 0)
    refute_match(/WARNING/, run_task)
  end

  test "APPLY=1 rewrites the numbers and leaves collisions and doubtful ones alone" do
    out = run_task(apply: "1")

    assert_equal [ "+393331234567", "+41791234567" ], @tenant.reload.values_at(:mobile_number, :forward_back_number)
    assert_equal "+393335550001", @contact.reload.phone
    assert_equal "+3902", @rule.reload.value
    assert_equal "333 555 0002", @colliding.reload.phone
    assert_equal "+393335550002", @twin.reload.phone
    assert_equal "33612345678", @other.reload.dedicated_number
    assert_includes out, "4 changed, 1 collisions"
  end

  test "a SIP address to forward to is neither rewritten nor listed as doubtful" do
    @other.update_columns(forward_back_number: "sip:user3331234567@example.com")
    refute_includes run_task(apply: "1"), "sip:"
    assert_equal "sip:user3331234567@example.com", @other.reload.forward_back_number
  end

  test "two tenants with one number in two spellings are left alone" do
    @other.update_columns(mobile_number: "+393331234567")
    assert_match(/^COLLISION Tenant mobile_number \+393331234567/, run_task(apply: "1"))
    assert_equal "3331234567", @tenant.reload.mobile_number
  end

  private

  def snapshot
    [ @tenant, @other, @contact, @colliding, @twin, @rule ].map { |row| row.reload.attributes }
  end

  def run_task(apply: nil)
    ENV["APPLY"] = apply
    task = Rake::Task["callscreen:normalize_numbers"]
    task.reenable
    capture_io { task.invoke }.first
  ensure
    ENV.delete("APPLY")
  end
end
