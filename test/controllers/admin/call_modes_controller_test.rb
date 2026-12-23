require "test_helper"

module Admin
  class CallModesControllerTest < ActionDispatch::IntegrationTest
    ROME = Time.find_zone!("Europe/Rome")

    setup do
      @admin = tenants(:default)
      @other = tenants(:other)
      [ @admin, @other ].each { |t| t.update!(password: "test-password-1234", password_confirmation: "test-password-1234") }
      travel_to ROME.local(2030, 1, 9, 15, 0)
      sign_in @other
    end

    test "each choice of the card ends when it says" do
      {
        [ "open", "1h" ]       => ROME.local(2030, 1, 9, 16, 0),
        [ "open", "4h" ]       => ROME.local(2030, 1, 9, 19, 0),
        [ "open", "morning" ]  => ROME.local(2030, 1, 10, 6, 0),
        [ "quiet", "1h" ]      => ROME.local(2030, 1, 9, 16, 0),
        [ "quiet", "morning" ] => ROME.local(2030, 1, 10, 6, 0),
        [ "quiet", "always" ]  => nil
      }.each do |(mode, choice), ends_at|
        post admin_call_mode_url, params: { mode: mode, for: choice }
        assert_redirected_to admin_root_path
        assert_equal [ mode, ends_at ], @other.reload.values_at(:call_mode, :call_mode_until), "#{mode} #{choice}"
      end

      post admin_call_mode_url, params: { mode: "normal" }
      assert_equal [ "normal", nil ], @other.reload.values_at(:call_mode, :call_mode_until)
    end

    test "until tomorrow morning follows the owner's time zone and morning hour" do
      @other.update!(time_zone: "Asia/Tokyo", tod_morning_hour: 8)
      # 15:00 in Rome is 23:00 in Tokyo.
      post admin_call_mode_url, params: { mode: "quiet", for: "morning" }
      assert_equal Time.find_zone!("Asia/Tokyo").local(2030, 1, 10, 8, 0), @other.reload.call_mode_until
    end

    test "normal screening chosen during the quiet hours lifts them until they end, not for good" do
      @other.update!(quiet_from_hour: 14, quiet_to_hour: 17)
      assert_equal "quiet", @other.current_call_mode

      post admin_call_mode_url, params: { mode: "normal" }

      @other.reload
      assert_equal "normal", @other.current_call_mode
      assert_equal ROME.local(2030, 1, 9, 17, 0), @other.call_mode_until
      assert_equal "quiet", @other.current_call_mode(at: ROME.local(2030, 1, 10, 15, 0))
    end

    test "an unknown mode or duration changes nothing" do
      [
        {}, { mode: "loud" }, { mode: "loud", for: "1h" }, { mode: "open" }, { mode: "open", for: "always" },
        { mode: "open", for: "2099-01-01" }, { mode: "quiet", for: "4h" }, { mode: "normal", for: "1h" },
        { mode: [ "open" ], for: "1h" }, { mode: "open", for: { "1h" => "1" } }
      ].each do |params|
        post admin_call_mode_url, params: params
        assert_response :unprocessable_content, params.inspect
      end
      assert_equal [ "normal", nil ], @other.reload.values_at(:call_mode, :call_mode_until)
    end

    test "a non-admin cannot change another tenant's mode" do
      post admin_call_mode_url(tenant_id: @admin.id), params: { mode: "quiet", for: "always" }
      assert_equal "normal", @admin.reload.call_mode
    end

    test "a super-admin switches the viewed tenant from its dashboard and stays there" do
      sign_out
      sign_in @admin
      get admin_root_url(tenant_id: @other.id)
      action = admin_call_mode_path(tenant_id: @other.id)
      assert_select "#call_mode form[method=post][action=?]", action, count: 7

      post action, params: { mode: "quiet", for: "always" }

      assert_redirected_to admin_root_path(tenant_id: @other.id)
      assert_equal "quiet", @other.reload.call_mode
      assert_equal "normal", @admin.reload.call_mode
      log = AuditLog.where(action: "set_call_mode").last
      assert_equal [ @admin.id, @other.id ], [ log.actor_id, log.tenant_id ]
    end

    test "nobody changes a mode without signing in" do
      sign_out
      post admin_call_mode_url, params: { mode: "quiet", for: "always" }
      assert_redirected_to new_tenant_session_path
      assert_equal "normal", @other.reload.call_mode
    end

    test "an unrelated outdated setting does not keep the owner from silencing the phone" do
      @other.update_columns(greeting_tone: "removed-tone")
      post admin_call_mode_url, params: { mode: "quiet", for: "1h" }
      assert_equal "quiet", @other.reload.call_mode
    end

    test "the card says what happens now and until when" do
      get admin_root_url
      assert_select "#call_mode_now", /\AUntil you change it, people you don't know talk to the assistant/

      post admin_call_mode_url, params: { mode: "open", for: "1h" }
      get admin_root_url
      assert_select "#call_mode_now", /\AUntil 16:00, people you don't know get through too/
      assert_select "[aria-labelledby=call_mode_open] .badge", "Active now"

      @other.update!(admin_locale: "it")
      post admin_call_mode_url, params: { mode: "quiet", for: "morning" }
      get admin_root_url
      assert_select "#call_mode h3", "Adesso"
      assert_select "#call_mode_now", /\AFino a domani alle 06:00 passano solo i contatti/
    end

    test "the card announces when the quiet hours begin and end" do
      @other.update!(quiet_from_hour: 22, quiet_to_hour: 7)
      get admin_root_url
      assert_select "#call_mode_now", /\AUntil 22:00, people you don't know talk to the assistant/

      travel_to ROME.local(2030, 1, 9, 22, 30)
      sign_in @other
      get admin_root_url
      assert_select "#call_mode_now", /\AUntil tomorrow at 07:00, only contacts/
    end

    private

    def sign_in(tenant)
      post tenant_session_url, params: { tenant: { email: tenant.email, password: "test-password-1234" } }
    end

    def sign_out
      delete destroy_tenant_session_url
    end
  end
end
