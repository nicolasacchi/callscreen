require "test_helper"

module Admin
  # Super-admins can browse any tenant via ?tenant_id= (viewing_tenant in
  # Admin::BaseController). Mutations were already audited with actor:; the
  # read side now writes one AuditLog entry per session per impersonated
  # tenant so silent cross-tenant browsing is visible in the audit trail.
  class ImpersonationAuditTest < ActionDispatch::IntegrationTest
    setup do
      @admin = tenants(:default)
      @admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      @other = tenants(:other)
      sign_in @admin
    end

    test "viewing another tenant writes an impersonate_tenant audit entry" do
      assert_difference -> { AuditLog.where(action: "impersonate_tenant").count }, 1 do
        get admin_calls_url(tenant_id: @other.id)
      end
      assert_response :success
      log = AuditLog.where(action: "impersonate_tenant").last
      assert_equal @admin.id, log.actor_id
      assert_equal @other.id, log.tenant_id
      assert_equal "Tenant", log.subject_type
      assert_equal @other.id, log.subject_id
      assert_equal "admin", log.metadata["source"]
    end

    test "repeated views of the same tenant are audited once per session" do
      assert_difference -> { AuditLog.where(action: "impersonate_tenant").count }, 1 do
        3.times { get admin_calls_url(tenant_id: @other.id) }
      end
    end

    test "viewing your own tenant via tenant_id is not impersonation" do
      assert_no_difference -> { AuditLog.where(action: "impersonate_tenant").count } do
        get admin_calls_url(tenant_id: @admin.id)
      end
      assert_response :success
    end

    test "plain requests without tenant_id are not audited" do
      assert_no_difference -> { AuditLog.where(action: "impersonate_tenant").count } do
        get admin_calls_url
      end
      assert_response :success
    end

    test "non-super-admin with tenant_id is scoped to self and not audited" do
      sign_out
      @other.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      sign_in @other
      assert_no_difference -> { AuditLog.where(action: "impersonate_tenant").count } do
        get admin_calls_url(tenant_id: @admin.id)
      end
      assert_response :success
    end

    private

    def sign_in(tenant)
      post tenant_session_url, params: {
        tenant: { email: tenant.email, password: "test-password-1234" }
      }
    end

    def sign_out
      delete destroy_tenant_session_url
    end
  end
end
