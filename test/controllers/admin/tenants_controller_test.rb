require "test_helper"

module Admin
  class TenantsControllerTest < ActionDispatch::IntegrationTest
    setup do
      @admin = tenants(:default)
      @admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      @other = tenants(:other)
      @other.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      sign_in @admin
    end

    test "index lists all tenants for super-admin" do
      get admin_tenants_url
      assert_response :success
      assert_match @admin.email, @response.body
      assert_match @other.email, @response.body
    end

    test "show renders for any tenant when super-admin" do
      get admin_tenant_url(@other)
      assert_response :success
    end

    test "non-super-admin is forbidden from index" do
      sign_out
      sign_in @other  # other.admin == false
      get admin_tenants_url
      assert_response :forbidden
    end

    test "create requires password and unique slug + valid mobile_number" do
      assert_difference -> { Tenant.count }, 1 do
        post admin_tenants_url, params: {
          tenant: {
            email: "newbie@example.test",
            password: "test-password-1234",
            password_confirmation: "test-password-1234",
            slug: "newbie",
            name: "Newbie",
            mobile_number: "+393881111111",
            railsdav_username: "newbie"
          }
        }
      end
      created = Tenant.find_by!(slug: "newbie")
      assert_redirected_to admin_tenant_path(created)
      refute created.super_admin?
      assert created.active
    end

    test "create rejects when password is missing" do
      assert_no_difference -> { Tenant.count } do
        post admin_tenants_url, params: {
          tenant: { email: "no-password@example.test", slug: "no-pw" }
        }
      end
      assert_response :unprocessable_content
    end

    test "create rejects duplicate mobile_number" do
      assert_no_difference -> { Tenant.count } do
        post admin_tenants_url, params: {
          tenant: {
            email: "dup@example.test",
            password: "test-password-1234",
            password_confirmation: "test-password-1234",
            slug: "dup",
            mobile_number: @admin.mobile_number  # already taken by default tenant
          }
        }
      end
      assert_response :unprocessable_content
    end

    test "update mutates per-tenant settings" do
      patch admin_tenant_url(@other), params: {
        tenant: {
          spam_sensitivity: "0.8",
          forward_back_number: "+393997776665",
          greeting_variant: "warm"
        }
      }
      assert_redirected_to admin_tenant_path(@other)
      @other.reload
      assert_in_delta 0.8, @other.spam_sensitivity, 0.001
      assert_equal "+393997776665", @other.forward_back_number
      assert_equal "warm", @other.greeting_variant
    end

    test "a SIP address to forward to is accepted and shown" do
      patch admin_tenant_url(@other), params: { tenant: { forward_back_number: "sip:name@sip.example.com" } }
      assert_redirected_to admin_tenant_path(@other)
      follow_redirect!
      assert_select "dd", "sip:name@sip.example.com"
    end

    test "destroy refuses on the default tenant" do
      assert_no_difference -> { Tenant.count } do
        delete admin_tenant_url(@admin)
      end
      assert_redirected_to admin_tenants_path
      assert_match(/Cannot delete the default tenant/, flash[:alert])
    end

    test "destroy refuses when the tenant still owns calls (restrict_with_error)" do
      @other.calls.create!(call_sid: "owned-call", from_number: "+393881111111", status: :completed)
      assert_no_difference -> { Tenant.count } do
        delete admin_tenant_url(@other)
      end
      assert_redirected_to admin_tenants_path
      assert_match(/Cannot delete/, flash[:alert])
    end

    test "destroy succeeds on a fresh tenant with no associations" do
      empty = Tenant.create!(
        email: "empty@example.test",
        password: "test-password-1234",
        password_confirmation: "test-password-1234",
        slug: "empty",
        admin: false, default_tenant: false
      )
      assert_difference -> { Tenant.count }, -1 do
        delete admin_tenant_url(empty)
      end
      assert_redirected_to admin_tenants_path
    end

    test "deleting the tenant being viewed ends on the list, not on an error" do
      empty = Tenant.create!(email: "viewed@example.test", password: "test-password-1234", slug: "viewed")
      delete admin_tenant_url(empty, tenant_id: empty.id)
      assert_redirected_to admin_tenants_path
      follow_redirect!
      assert_response :success
      assert_select ".flash.notice"
    end

    test "show lists the tenant's calls with links that open them in that tenant's view" do
      get admin_tenant_url(@other)
      assert_select ".empty-state"

      call = @other.calls.create!(call_sid: "linked-call", from_number: "+393881111111", status: :completed)
      get admin_tenant_url(@other)
      assert_select ".empty-state", count: 0
      assert_select "td a[href=?]", admin_call_path(call, tenant_id: @other.id)

      get admin_call_url(call, tenant_id: @other.id)
      assert_response :success
    end

    test "only Italian and English are offered as greeting languages, plus the one already stored" do
      get new_admin_tenant_url
      assert_equal %w[it-IT en-US], greeting_language_options

      @other.update_columns(greeting_language: "de-DE")
      get edit_admin_tenant_url(@other)
      assert_equal %w[it-IT en-US de-DE], greeting_language_options
      assert_select "select#tenant_greeting_language option[selected][value='de-DE']"

      patch admin_tenant_url(@other), params: { tenant: { name: "Renamed", greeting_language: "de-DE" } }
      assert_redirected_to admin_tenant_path(@other)
      assert_equal "de-DE", @other.reload.greeting_language
    end

    test "a posted voicemail_prompt is ignored" do
      patch admin_tenant_url(@other), params: { tenant: { name: "Renamed", voicemail_prompt: "New prompt" } }
      assert_redirected_to admin_tenant_path(@other)
      assert_nil @other.reload.voicemail_prompt
    end

    test "an Italian console shows the tenant pages, errors and refusals in Italian" do
      @admin.update!(admin_locale: "it")
      @other.calls.create!(call_sid: "owned-call-it", from_number: "+393881111111", status: :completed)

      get admin_tenants_url
      assert_select "a.btn", "Nuovo tenant"
      get admin_tenant_url(@other)
      assert_response :success
      assert_select "h3", "Ultime 20 chiamate (di questo tenant)"
      get edit_admin_tenant_url(@other)
      assert_select "h1", "Modifica Other Tenant"
      assert_select "input[type=submit][value=?]", "Aggiorna Tenant"

      post admin_tenants_url, params: { tenant: { email: "no-password@example.test", slug: "no-pw" } }
      assert_response :unprocessable_content
      assert_select ".flash.alert", text: "Password è obbligatoria per un nuovo tenant"

      delete admin_tenant_url(@other)
      assert_equal "Tenant non eliminato. Esistono ancora dati collegati (chiamate)", flash[:alert]
    end

    private

    def greeting_language_options
      css_select("select#tenant_greeting_language option").map { |option| option["value"] }
    end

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
