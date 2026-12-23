require "test_helper"

class TagTest < ActiveSupport::TestCase
  setup do
    @tenant = tenants(:default)
    @contact = contacts(:regular)
  end

  test "assigning an accented tag again reuses it, whatever the case" do
    Tag.assign_csv(@contact, "PAPÀ, Lavoro", tenant: @tenant)

    assert_no_difference -> { Tag.count } do
      Tag.assign_csv(@contact, "PAPÀ, Lavoro", tenant: Tenant.find(@tenant.id))
      Tag.assign_csv(@contact, "papà, LAVORO", tenant: Tenant.find(@tenant.id))
    end
    assert_equal [ "Lavoro", "PAPÀ" ], @contact.reload.tags.map(&:name).sort
  end

  test "an empty list removes the tags" do
    Tag.assign_csv(@contact, "PAPÀ", tenant: @tenant)
    Tag.assign_csv(@contact, " , ", tenant: @tenant)
    assert_empty @contact.reload.tags
  end
end
