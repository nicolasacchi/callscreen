require "test_helper"

# Cross-controller proof that a non-super-admin tenant only sees its own
# data, regardless of which admin page they hit. The default tenant is
# super-admin so we use the `other` tenant for these checks.
module Admin
  class ScopingTest < ActionDispatch::IntegrationTest
    setup do
      @other = tenants(:other)
      @other.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: {
        tenant: { email: @other.email, password: "test-password-1234" }
      }
    end

    test "calls index excludes other tenants' calls" do
      foreign_call = tenants(:default).calls.create!(call_sid: "scope-foreign-1", from_number: "+390000000001", status: :completed)
      own_call     = @other.calls.create!(call_sid: "scope-own-1",     from_number: "+390000000002", status: :completed)
      get admin_calls_url
      assert_response :success
      assert_match own_call.from_number,     @response.body
      assert_no_match foreign_call.from_number, @response.body
    end

    test "calls show 404s on a foreign call" do
      foreign_call = tenants(:default).calls.create!(call_sid: "scope-foreign-2", from_number: "+390000000003", status: :completed)
      get admin_call_url(foreign_call)
      assert_response :not_found
    end

    test "contacts index excludes other tenants' contacts" do
      foreign_phone = "+395550000111"
      tenants(:default).contacts.create!(phone: foreign_phone)
      get admin_contacts_url
      assert_response :success
      assert_no_match foreign_phone, @response.body
    end

    test "rules index excludes other tenants' rules" do
      tenants(:default).rules.create!(rule_type: :prefix, action: :block, value: "+9999999", description: "default-only")
      @other.rules.create!(rule_type: :prefix, action: :block, value: "+8888888", description: "mine")
      get admin_rules_url
      assert_response :success
      assert_match "mine", @response.body
      assert_no_match "default-only", @response.body
    end

    test "non-super-admin cannot reach Tenants index" do
      get admin_tenants_url
      assert_response :forbidden
    end

    test "non-super-admin cannot reach global Settings" do
      get admin_settings_url
      assert_response :forbidden
    end

    test "non-super-admin can edit their own profile" do
      get edit_admin_profile_url
      assert_response :success
    end

    test "profile update changes only own row" do
      patch admin_profile_url, params: { tenant: { name: "New Name" } }
      assert_redirected_to admin_profile_path
      assert_equal "New Name", @other.reload.name
      assert_not_equal "New Name", tenants(:default).reload.name
    end

    test "a super-admin can open and act on the rows of another tenant's lists" do
      delete destroy_tenant_session_url
      admin = tenants(:default)
      admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: { tenant: { email: admin.email, password: "test-password-1234" } }
      contact = contacts(:other_unknown)
      call = @other.calls.create!(call_sid: "scope-row-1", from_number: contact.phone, contact: contact, status: :unknown)

      get admin_calls_url(tenant_id: @other.id)
      hrefs = css_select("tbody a[href^='/admin']").map { |a| a["href"] }
      assert_equal [ admin_call_path(call, tenant_id: @other.id), admin_contact_path(contact, tenant_id: @other.id) ].sort, hrefs.sort
      hrefs.each do |href|
        get href
        assert_response :success
      end

      get admin_call_url(call, tenant_id: @other.id)
      post css_select("form[action*=mark_spam]").first["action"]
      assert call.reload.spam?
      follow_redirect!
      assert_response :success

      get admin_contacts_url(tenant_id: @other.id)
      assert_select "form input[type=hidden][name=tenant_id][value='#{@other.id}']"
    end

    test "a super-admin editing another tenant's contact picks from that tenant's phrases" do
      delete destroy_tenant_session_url
      admin = tenants(:default)
      admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: { tenant: { email: admin.email, password: "test-password-1234" } }
      theirs = @other.phrases.create!(slug: "other_only", label: "Other only", text_it: "Ciao")

      get edit_admin_contact_url(contacts(:other_unknown), tenant_id: @other.id)
      assert_response :success
      assert_select "input[type=checkbox][value='#{theirs.id}']"
    end

    test "the profile is always the super-admin's own, and never looks like the viewed tenant's" do
      sign_in_as_super_admin

      get admin_contacts_url(tenant_id: @other.id)
      assert_select ".tenant-note"
      assert_select "nav a[href=?]", admin_profile_path, text: "Profile"

      [ admin_profile_path, edit_admin_profile_path ].each do |path|
        get path, params: { tenant_id: @other.id }
        assert_redirected_to path
        follow_redirect!
        assert_response :success
        assert_select ".tenant-note", count: 0
        assert_select "[href*=tenant_id], [action*=tenant_id]", count: 0
      end

      # Whatever still posts one: the refused form is the admin's own, unbannered.
      patch admin_profile_url(tenant_id: @other.id), params: { tenant: { spam_sensitivity: "2" } }
      assert_response :unprocessable_content
      assert_select ".tenant-note", count: 0
      delete admin_voice_sample_url(tenant_id: @other.id)
      assert_redirected_to edit_admin_profile_path
    end

    test "getting started on another tenant's dashboard leads to that tenant's settings" do
      sign_in_as_super_admin
      get admin_root_url(tenant_id: @other.id)
      assert_select ".card li a[href=?]", edit_admin_tenant_path(@other, tenant_id: @other.id), count: 3
      assert_select ".card a[href*='/admin/profile']", count: 0

      tenants(:default).calls.destroy_all
      get admin_root_url
      assert_select ".card li a[href=?]", edit_admin_profile_path, count: 3
    end

    test "a super-admin can edit and delete the viewed tenant's phrases and tags" do
      sign_in_as_super_admin
      @other.update_columns(greeting_voice: "if_sara")
      phrase = @other.phrases.create!(slug: "theirs", label: "Theirs", text_it: "Ciao")
      phrase.update_columns(render_status: "rendered")
      tag = @other.tags.create!(name: "theirs")

      get admin_phrases_url(tenant_id: @other.id)
      assert_select "a[href=?]", edit_admin_phrase_path(phrase, tenant_id: @other.id)
      assert_select "source[src=?]", "/greetings/theirs/if_sara/natural.wav"
      assert_select "td", "Other Tenant"
      assert_select "td", text: "Yours", count: 0

      get admin_phrase_url(phrase, tenant_id: @other.id)
      assert_select "form[action=?]", admin_phrase_path(phrase, tenant_id: @other.id)
      assert_select "dd", "Other Tenant"

      get admin_tags_url(tenant_id: @other.id)
      assert_select "form[action=?]", admin_tag_path(tag, tenant_id: @other.id)
    end

    private

    def sign_in_as_super_admin
      delete destroy_tenant_session_url
      admin = tenants(:default)
      admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: { tenant: { email: admin.email, password: "test-password-1234" } }
    end
  end
end
