require "test_helper"

module Admin
  class SettingsControllerTest < ActionDispatch::IntegrationTest
    setup do
      @admin = tenants(:default)
      @admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      @other = tenants(:other)
      @other.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      sign_in @admin
    end

    test "show renders the settings form for super-admin" do
      get admin_settings_url
      assert_response :success
      assert_match "spam_sensitivity", @response.body
    end

    test "show is forbidden for non-super-admin" do
      sign_out
      sign_in @other
      get admin_settings_url
      assert_response :forbidden
    end

    test "update is forbidden for non-super-admin and persists nothing" do
      sign_out
      sign_in @other
      assert_no_difference -> { Setting.count } do
        patch admin_settings_url, params: { settings: { "spam_sensitivity" => "0.9" } }
      end
      assert_response :forbidden
    end

    test "unauthenticated requests redirect to login" do
      sign_out
      get admin_settings_url
      assert_redirected_to new_tenant_session_path
      patch admin_settings_url, params: { settings: { "spam_sensitivity" => "0.9" } }
      assert_redirected_to new_tenant_session_path
      assert_nil Setting.find_by(key: "spam_sensitivity")
    end

    test "update persists valid values and redirects with notice" do
      patch admin_settings_url, params: {
        settings: {
          "spam_sensitivity" => "0.8",
          "auto_delete_days" => "60",
          "greeting_text" => "Pronto, chi parla?"
        }
      }
      assert_redirected_to admin_settings_path
      assert_equal "Settings updated.", flash[:notice]
      assert_equal "0.8",  Setting.get("spam_sensitivity")
      assert_equal "60",   Setting.get("auto_delete_days")
      assert_equal "Pronto, chi parla?", Setting.get("greeting_text")
    end

    test "update ignores keys that are not in Setting::DEFAULTS" do
      assert_no_difference -> { Setting.count } do
        patch admin_settings_url, params: { settings: { "not_a_real_key" => "x" } }
      end
      assert_redirected_to admin_settings_path
      assert_equal "Settings updated.", flash[:notice]
      assert_nil Setting.find_by(key: "not_a_real_key")
    end

    test "update rejects a retention window of zero days" do
      patch admin_settings_url, params: { settings: { "auto_delete_days" => "0" } }
      assert_response :unprocessable_content
      assert_select ".flash.alert", text: /Invalid value for Auto delete days/
      assert_equal "30", Setting.get("auto_delete_days"), "rejected value must not persist"
    end

    test "update rejects a retention window above the maximum" do
      patch admin_settings_url, params: { settings: { "auto_delete_transcripts_days" => "99999" } }
      assert_response :unprocessable_content
      assert_select ".flash.alert", text: /Invalid value for Auto delete transcripts days/
      assert_equal "30", Setting.get("auto_delete_transcripts_days")
    end

    test "update rejects an out-of-range spam sensitivity" do
      patch admin_settings_url, params: { settings: { "spam_sensitivity" => "1.5" } }
      assert_response :unprocessable_content
      assert_select ".flash.alert", text: /Invalid value for Spam sensitivity/
      assert_equal "0.5", Setting.get("spam_sensitivity")
    end

    test "update rejects a malformed telnyx phone number" do
      patch admin_settings_url, params: { settings: { "telnyx_phone_number" => "not-a-number" } }
      assert_response :unprocessable_content
      assert_select ".flash.alert", text: /Invalid value for Telnyx phone number/
      assert_equal "+390999000001", Setting.get("telnyx_phone_number")
    end

    test "one invalid value saves nothing and keeps everything that was typed on the page" do
      assert_no_difference -> { Setting.count } do
        patch admin_settings_url, params: {
          settings: { "spam_sensitivity" => "0.7", "auto_delete_days" => "0", "greeting_text" => "Pronto <chi> parla?" }
        }
      end
      assert_response :unprocessable_content
      assert_equal "0.5", Setting.get("spam_sensitivity")
      assert_select "input[name='settings[spam_sensitivity]'][value='0.7']:not([aria-invalid])"
      assert_select "input[name='settings[auto_delete_days]'][value='0'][aria-invalid='true']"
      assert_select "textarea[name='settings[greeting_text]']", text: "Pronto <chi> parla?"
      assert_select ".flash.alert", text: /Auto delete days/
      assert_select ".flash.alert", text: /Spam sensitivity/, count: 0
    end

    test "a row left over from a removed setting neither breaks the page nor can be edited" do
      Setting.create!(key: "greeting_voice", value: "im_nicola")

      get admin_settings_url
      assert_response :success
      assert_select "[name='settings[greeting_voice]']", count: 0

      patch admin_settings_url, params: { settings: { "greeting_voice" => "if_sara" } }
      assert_equal "im_nicola", Setting.find_by!(key: "greeting_voice").value
    end

    test "an Italian console shows the page and its errors in Italian" do
      @admin.update!(admin_locale: "it")

      get admin_settings_url
      assert_response :success
      assert_select "h1", "Impostazioni"
      assert_select "label[for=settings_spam_sensitivity]", "Soglia spam"

      patch admin_settings_url, params: { settings: { "spam_sensitivity" => "2" } }
      assert_response :unprocessable_content
      assert_select ".flash.alert", text: /Valore non valido per «Soglia spam»/
    end

    test "update with no settings param redirects with notice" do
      patch admin_settings_url
      assert_redirected_to admin_settings_path
      assert_equal "Settings updated.", flash[:notice]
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
