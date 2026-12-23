require "test_helper"

module Admin
  class ProfilesControllerTest < ActionDispatch::IntegrationTest
    setup do
      @tenant = tenants(:other)
      @tenant.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: {
        tenant: { email: @tenant.email, password: "test-password-1234" }
      }
    end

    test "a wrong password is explained on the login page, in the console's language" do
      delete destroy_tenant_session_url
      post tenant_session_url, params: { tenant: { email: @tenant.email, password: "not-the-password" } }

      assert_select ".flash.alert", text: /password non validi/
      assert_select "main.auth input[type=submit][value=?]", "Accedi"
    end

    test "show renders the current tenant's profile" do
      get admin_profile_url
      assert_response :success
      assert_match @tenant.display_name, @response.body
    end

    test "edit renders the form" do
      get edit_admin_profile_url
      assert_response :success
      assert_match(/<form/, @response.body)
    end

    test "the time zone select shows the stored zone, so saving the form keeps it" do
      @tenant.update_columns(time_zone: "Europe/Rome")

      get edit_admin_profile_url

      assert_select "select#tenant_time_zone option[selected][value='Europe/Rome']"
      assert_select "select#tenant_time_zone option[selected]", count: 1
    end

    test "quiet hours and a SIP address can be set and are shown on the profile" do
      patch admin_profile_url, params: {
        tenant: { quiet_from_hour: "22", quiet_to_hour: "7", forward_back_number: "sip:name@sip.example.com" }
      }
      assert_redirected_to admin_profile_path
      follow_redirect!
      assert_select "dd", "from 22:00 to 7:00"
      assert_select "dd", "sip:name@sip.example.com"
      assert_select "a[href^='tel:sip']", count: 0

      patch admin_profile_url, params: { tenant: { quiet_from_hour: "", quiet_to_hour: "" } }
      assert_equal [ nil, nil ], @tenant.reload.values_at(:quiet_from_hour, :quiet_to_hour)
    end

    test "quiet hours with only one end are explained in the console's language" do
      @tenant.update!(admin_locale: "it")
      patch admin_profile_url, params: { tenant: { quiet_from_hour: "22", quiet_to_hour: "" } }
      assert_equal "Per «Quando non disturbare» indica sia l'inizio sia la fine, oppure lascia vuoti entrambi", error_text
      assert_select "input[name='tenant[quiet_from_hour]'][value='22']"
      assert_nil @tenant.reload.quiet_from_hour
    end

    test "update mutates the current tenant" do
      patch admin_profile_url, params: {
        tenant: {
          name: "Updated Name",
          spam_sensitivity: "0.7",
          ntfy_url: "https://ntfy.test/x",
          greeting_variant: "warm"
        }
      }
      assert_redirected_to admin_profile_path
      @tenant.reload
      assert_equal "Updated Name", @tenant.name
      assert_in_delta 0.7, @tenant.spam_sensitivity, 0.001
      assert_equal "https://ntfy.test/x", @tenant.ntfy_url
      assert_equal "warm", @tenant.greeting_variant
    end

    test "update can toggle auto_report_spam_globally (P2-7 opt-in)" do
      refute @tenant.auto_report_spam_globally
      patch admin_profile_url, params: { tenant: { auto_report_spam_globally: "1" } }
      assert @tenant.reload.auto_report_spam_globally
    end

    test "update sets time_zone and time-of-day slot hours" do
      patch admin_profile_url, params: {
        tenant: {
          time_zone:          "Europe/London",
          tod_morning_hour:   "7",
          tod_afternoon_hour: "13",
          tod_evening_hour:   "19",
          tod_night_hour:     "23"
        }
      }
      assert_redirected_to admin_profile_path
      @tenant.reload
      assert_equal "Europe/London", @tenant.time_zone
      assert_equal 7,  @tenant.tod_morning_hour
      assert_equal 13, @tenant.tod_afternoon_hour
      assert_equal 19, @tenant.tod_evening_hour
      assert_equal 23, @tenant.tod_night_hour
    end

    test "update rejects out-of-order time-of-day hours" do
      patch admin_profile_url, params: {
        tenant: {
          tod_morning_hour: "12", tod_afternoon_hour: "6",
          tod_evening_hour: "18", tod_night_hour: "22"
        }
      }
      assert_response :unprocessable_content
      assert_equal 6, @tenant.reload.tod_morning_hour, "rejected update must not persist"
    end

    test "update rejects an unrecognized time_zone" do
      patch admin_profile_url, params: { tenant: { time_zone: "Mars/Olympus_Mons" } }
      assert_response :unprocessable_content
    end

    test "update rejects an invalid ntfy_url pointing at a private host (SSRF guard)" do
      patch admin_profile_url, params: { tenant: { ntfy_url: "http://169.254.169.254/x" } }
      assert_response :unprocessable_content
    end

    test "a tenant cannot change the number that routes forwarded calls to them" do
      original = @tenant.mobile_number
      patch admin_profile_url, params: { tenant: { mobile_number: "+393470000001", name: "Still Saved" } }

      assert_redirected_to admin_profile_path
      assert_equal original, @tenant.reload.mobile_number
      assert_equal "Still Saved", @tenant.name
    end

    test "an administrator can change their own mobile_number, and an invalid one is refused" do
      admin = tenants(:default)
      admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      delete destroy_tenant_session_url
      post tenant_session_url, params: { tenant: { email: admin.email, password: "test-password-1234" } }

      patch admin_profile_url, params: { tenant: { mobile_number: "not-a-number" } }
      assert_response :unprocessable_content

      patch admin_profile_url, params: { tenant: { mobile_number: "+393470000002" } }
      assert_redirected_to admin_profile_path
      assert_equal "+393470000002", admin.reload.mobile_number
    end

    test "the forward-back number must stay within the allowed prefixes" do
      original = @tenant.forward_back_number
      patch admin_profile_url, params: { tenant: { forward_back_number: "+18095550100" } }

      assert_response :unprocessable_content
      assert_equal original, @tenant.reload.forward_back_number

      patch admin_profile_url, params: { tenant: { forward_back_number: "+393471112223" } }
      assert_redirected_to admin_profile_path
      assert_equal "+393471112223", @tenant.reload.forward_back_number
    end

    test "update cannot mass-assign :admin or :slug or :email" do
      original_admin = @tenant.admin
      patch admin_profile_url, params: {
        tenant: {
          admin: true,
          slug: "hijacked",
          email: "hijacked@example.test"
        }
      }
      @tenant.reload
      assert_equal original_admin, @tenant.admin, "self-edit must not change admin flag"
      assert_not_equal "hijacked", @tenant.slug
      assert_not_equal "hijacked@example.test", @tenant.email
    end

    test "update of a different tenant's data is impossible (no tenant_id route)" do
      other = tenants(:default)
      patch admin_profile_url, params: { tenant: { name: "Took Over" } }
      assert_redirected_to admin_profile_path
      assert_not_equal "Took Over", other.reload.name
      assert_equal "Took Over", @tenant.reload.name
    end

    test "update joins voice_rotation_voices checkboxes into a comma string and resets the cursor" do
      @tenant.update_columns(voice_rotation_voices: "im_nicola", voice_rotation_index: 3)
      patch admin_profile_url, params: {
        tenant: { voice_rotation_voices: [ "", "im_nicola", "cb_it" ] }
      }
      assert_redirected_to admin_profile_path
      @tenant.reload
      assert_equal "im_nicola,cb_it", @tenant.voice_rotation_voices
      assert_equal 0, @tenant.voice_rotation_index
    end

    test "update leaves the voice rotation cursor alone when the list is unchanged" do
      @tenant.update_columns(voice_rotation_voices: "im_nicola,cb_it", voice_rotation_index: 3)
      patch admin_profile_url, params: {
        tenant: { voice_rotation_voices: [ "im_nicola", "cb_it" ] }
      }
      assert_redirected_to admin_profile_path
      assert_equal 3, @tenant.reload.voice_rotation_index
    end

    test "update assigns the default phrase pool and resets the phrase cursor" do
      phrase = phrases(:informal_tu)
      @tenant.update_columns(phrase_rotation_index: 5)
      patch admin_profile_url, params: {
        tenant: { default_pool_phrase_ids: [ phrase.id ] }
      }
      assert_redirected_to admin_profile_path
      @tenant.reload
      assert_equal [ phrase.id ], @tenant.default_pool_phrases.pluck(:id)
      assert_equal 0, @tenant.phrase_rotation_index
    end

    test "update leaves the phrase cursor alone when the default pool is unchanged" do
      phrase = phrases(:informal_tu)
      @tenant.tenant_phrases.create!(phrase: phrase, position: 0)
      @tenant.update_columns(phrase_rotation_index: 5)
      patch admin_profile_url, params: {
        tenant: { default_pool_phrase_ids: [ phrase.id ] }
      }
      assert_redirected_to admin_profile_path
      assert_equal 5, @tenant.reload.phrase_rotation_index
    end

    test "update drops removed phrases from the default pool" do
      keep    = phrases(:informal_tu)
      dropped = phrases(:warm)
      @tenant.tenant_phrases.create!(phrase: keep, position: 0)
      @tenant.tenant_phrases.create!(phrase: dropped, position: 1)
      patch admin_profile_url, params: {
        tenant: { default_pool_phrase_ids: [ keep.id ] }
      }
      assert_redirected_to admin_profile_path
      assert_equal [ keep.id ], @tenant.default_pool_phrases.reload.pluck(:id)
    end

    test "a posted voicemail_prompt is ignored: callers never hear it" do
      @tenant.update_columns(voicemail_prompt: "Old prompt")
      patch admin_profile_url, params: { tenant: { name: "Renamed", voicemail_prompt: "New prompt" } }

      assert_redirected_to admin_profile_path
      assert_equal "Renamed", @tenant.reload.name
      assert_equal "Old prompt", @tenant.voicemail_prompt
      get edit_admin_profile_url
      assert_select "[name='tenant[voicemail_prompt]']", count: 0
    end

    test "a stored greeting language that is no longer offered stays selected" do
      @tenant.update_columns(greeting_language: "fr-FR")
      get edit_admin_profile_url
      assert_select "select#tenant_greeting_language option[selected][value='fr-FR']"

      patch admin_profile_url, params: { tenant: { name: "Renamed", greeting_language: "fr-FR" } }
      assert_redirected_to admin_profile_path
      assert_equal "fr-FR", @tenant.reload.greeting_language
    end

    test "an Italian console shows the profile pages in Italian" do
      @tenant.update!(admin_locale: "it", voice_sample_path: "tenant_x.wav",
                      voice_clone_consent_at: Time.utc(2026, 9, 8, 12, 5))
      Phrase.create!(tenant: @tenant, slug: "solo_mattina", label: "Buongiorno", kind: "user",
                     text_it: "Buongiorno", time_of_day: "morning")

      get admin_profile_url
      assert_response :success
      assert_select "h1", "Profilo"
      assert_select "dt", "Durata massima della segreteria"

      get edit_admin_profile_url
      assert_response :success
      assert_select "h1", "Modifica profilo"
      assert_select "fieldset legend", text: /Voci da includere/
      assert_match "Consenso registrato il 08/09/2026 14:05", @response.body
      assert_match "(mattina)", @response.body
    end

    test "an Italian console explains rejected forms in Italian" do
      @tenant.update!(admin_locale: "it")

      patch admin_profile_url, params: { tenant: { spam_sensitivity: "2", time_zone: "Mars/Olympus_Mons", forward_back_number: "+18095550100" } }
      assert_equal "Numero di trasferimento deve iniziare con +39, " \
                   "Soglia spam deve essere minore o uguale a 1.0 e Fuso orario non riconosciuto", error_text

      post admin_contacts_url, params: { contact: { phone: "" } }
      assert_equal "Telefono non può essere vuoto", error_text

      post admin_rules_url, params: { rule: { rule_type: "keyword", action: "allow", value: "" } }
      assert_equal "Valore non può essere vuoto Azione deve essere «blocca» per una regola a parola chiave", error_text
    end

    private

    def error_text
      assert_response :unprocessable_content
      css_select(".flash.alert").text.squish
    end
  end
end
