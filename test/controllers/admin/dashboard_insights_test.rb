require "test_helper"

module Admin
  class DashboardInsightsTest < ActionDispatch::IntegrationTest
    setup do
      @tenant = tenants(:default)
      @tenant.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: { tenant: { email: @tenant.email, password: "test-password-1234" } }
    end

    test "dashboard renders the screening insights panel (P2-6)" do
      @tenant.update!(admin_locale: "it")
      @tenant.calls.create!(call_sid: "ins-1", from_number: "+390000000001", status: :spam)
      get admin_root_url
      assert_response :success
      assert_match I18n.t("admin.dashboard.insights_title", days: 30, locale: :it), @response.body
    end

    test "the Italian dashboard has no English headings" do
      @tenant.update!(admin_locale: "it")
      get admin_root_url
      assert_response :success
      assert_select "h1", "Cruscotto"
      assert_no_match(/Today Total|Today Spam|Today Legit|All Calls|Whitelisted|Blacklisted|Calls \(30 days\)|Recent Calls|AI Reason|>Time<|>Status<|>Number</, @response.body)
    end

    test "today and the daily chart follow the tenant's zone, not UTC or the app zone" do
      @tenant.update!(time_zone: "Asia/Tokyo")
      tokyo = Time.find_zone("Asia/Tokyo")
      # 00:30 on the 10th in Tokyo is still the 9th in UTC and in Rome.
      @tenant.calls.create!(call_sid: "tz-1", from_number: "+390000000011", status: :spam, created_at: tokyo.local(2030, 3, 10, 0, 30))
      @tenant.calls.create!(call_sid: "tz-2", from_number: "+390000000012", status: :spam, created_at: tokyo.local(2030, 3, 9, 23, 30))

      travel_to tokyo.local(2030, 3, 10, 1, 0) do
        post tenant_session_url, params: { tenant: { email: @tenant.email, password: "test-password-1234" } }
        get admin_root_url
      end
      assert_response :success
      assert_select "a.stat-card", text: /Today Total\s+1\z/
      assert_select "a.stat-card", text: /Today Spam\s+1\z/
      assert_includes @response.body, '["09/03",1],["10/03",1]'
    end

    test "cards and top spam numbers lead to the matching lists" do
      @tenant.calls.create!(call_sid: "top-1", from_number: "+390000000021", status: :spam)
      get admin_root_url
      assert_select "a.stat-card[href=?]", admin_contacts_path(list: "blocked"), text: /Blacklisted\s+1/
      assert_select "a.stat-card[href=?]", admin_contacts_path(list: "trusted"), text: /Whitelisted\s+1/
      assert_select "a[href=?]", admin_calls_path(q: "+390000000021"), text: "+390000000021" do |links|
        get links.first["href"]
      end
      assert_select "tbody tr", count: 1
    end

    test "a tenant with no calls sees the number to forward to" do
      @tenant.calls.destroy_all
      get admin_root_url
      assert_response :success
      assert_select ".card li strong", text: Setting.get("telnyx_phone_number")
      assert_select ".empty-state", count: 1

      @tenant.update!(dedicated_number: "+390999000777")
      get admin_root_url
      assert_select ".card li strong", text: "+390999000777"
    end
  end
end
