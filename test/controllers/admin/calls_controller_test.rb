require "test_helper"

module Admin
  class CallsControllerTest < ActionDispatch::IntegrationTest
    setup do
      @tenant = tenants(:default)
      @tenant.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: {
        tenant: { email: @tenant.email, password: "test-password-1234" }
      }
    end

    test "mark_spam creates an audit log entry" do
      call = calls(:screening)
      assert_difference "AuditLog.count", 1 do
        post mark_spam_admin_call_url(call)
      end
      log = AuditLog.recent.first
      assert_equal "mark_spam", log.action
      assert_equal "Call", log.subject_type
      assert_equal call.id, log.subject_id
      assert_equal @tenant.id, log.actor_id
      assert_equal @tenant.id, log.tenant_id
      assert_equal "spam", call.reload.status
    end

    test "mark_legit creates an audit log entry" do
      call = calls(:screening)
      assert_difference "AuditLog.count", 1 do
        post mark_legit_admin_call_url(call)
      end
      assert_equal "mark_legit", AuditLog.recent.first.action
      assert_equal "legit", call.reload.status
    end

    test "block_number creates an audit log entry and blacklists" do
      call = calls(:screening)
      assert_difference "AuditLog.count", 1 do
        post block_number_admin_call_url(call)
      end
      log = AuditLog.recent.first
      assert_equal "block_number", log.action
      assert_not_nil log.metadata["contact_id"]

      contact = @tenant.contacts.find_by(phone: call.from_number)
      assert contact.blacklisted
      assert_not contact.whitelisted, "block must clear whitelist flag if it was set"
    end

    test "a withheld caller cannot be trusted or blocked, since that would apply to every withheld caller" do
      call = @tenant.calls.create!(call_sid: "anon-list-1", from_number: "anonymous", status: :uncertain)

      assert_no_difference -> { @tenant.contacts.count } do
        post whitelist_number_admin_call_url(call)
        post block_number_admin_call_url(call)
      end
      assert_redirected_to admin_call_path(call)
      assert_match(/cannot be trusted or blocked/, flash[:alert])

      get admin_call_url(call)
      assert_select "form[action=?]", whitelist_number_admin_call_path(call), count: 0
      assert_select "form[action=?]", block_number_admin_call_path(call), count: 0
    end

    test "whitelist_number marks contact trusted and creates audit log" do
      call = calls(:screening)
      contact = @tenant.contacts.find_by(phone: call.from_number)
      contact&.update!(blacklisted: true)  # ensure block flag clears

      assert_difference "AuditLog.count", 1 do
        post whitelist_number_admin_call_url(call)
      end
      log = AuditLog.recent.first
      assert_equal "whitelist_number", log.action
      assert_equal call.id, log.subject_id

      contact = @tenant.contacts.find_by(phone: call.from_number)
      assert contact.whitelisted
      assert_not contact.blacklisted, "whitelist must clear blacklist flag if it was set"
    end

    test "search uses sanitize_sql_like (NEW M9)" do
      @tenant.calls.create!(call_sid: "search-test-001", from_number: "+393339999999", status: :completed)
      @tenant.calls.create!(call_sid: "search-test-002", from_number: "+39_LITERAL",   status: :completed)

      # Underscore is a LIKE wildcard. With sanitize_sql_like applied, it should
      # match only the literal underscore, not any single char.
      get admin_calls_url(q: "_LITERAL")
      assert_response :success
      assert_match "+39_LITERAL", @response.body
      assert_no_match "+393339999999", @response.body
    end

    test "pagination links stay on the list whatever the query string says" do
      Call.insert_all!(Array.new(26) { |i| { tenant_id: @tenant.id, call_sid: "page-#{i}", from_number: "+390000000100", status: 6, created_at: Time.current, updated_at: Time.current } })
      hostile = { script_name: "javascript:alert(1)//", host: "evil.example", protocol: "javascript", controller: "foo", action: "show" }
      get "#{admin_calls_path}?#{{ q: "+390000000100", **hostile }.to_query}"
      assert_response :success
      assert_select "nav.pagination a[rel=next]" do |links|
        uri = URI.parse(links.first["href"])
        assert_nil uri.host
        assert_equal admin_calls_path, uri.path
        assert_equal({ "page" => "2", "q" => "+390000000100" }, Rack::Utils.parse_query(uri.query).slice("page", "q"))
      end
    end

    test "show renders the name and organisation the caller stated" do
      call = @tenant.calls.create!(
        call_sid: "show-declared-001", from_number: "+393331110001", status: :legit,
        ai_classification: { "classification" => "legit", "confidence" => 0.8, "reason" => "delivery",
                             "caller_name" => "Mario Rossi", "caller_org" => "BRT Corriere" }
      )

      get admin_call_url(call)
      assert_response :success
      assert_match "Stated name", @response.body
      assert_match "Mario Rossi", @response.body
      assert_match "Stated organisation", @response.body
      assert_match "BRT Corriere", @response.body
    end

    test "show escapes markup in the stated name" do
      call = @tenant.calls.create!(
        call_sid: "show-declared-002", from_number: "+393331110002", status: :legit,
        ai_classification: { "classification" => "legit", "confidence" => 0.8, "reason" => "ok",
                             "caller_name" => "<b>Mario</b>" }
      )

      get admin_call_url(call)
      assert_response :success
      assert_includes @response.body, "&lt;b&gt;Mario&lt;/b&gt;"
      assert_not_includes @response.body, "<b>Mario</b>"
    end

    test "show marks an auto-captured address-book entry as unverified" do
      call = @tenant.calls.create!(
        call_sid: "show-origin-001", from_number: "+393331110003", status: :legit,
        external_lookup_meta: { "policy" => "screen", "via" => "own", "origin" => "caller",
                                "name" => "Idraulico Bianchi" }
      )

      get admin_call_url(call)
      assert_response :success
      assert_match "Added automatically · unverified", @response.body
      assert_match "Idraulico Bianchi", @response.body
      assert_no_match "A family member", @response.body
    end

    test "show keeps the family badge once railsdav has copied the contact into the operator's book" do
      call = @tenant.calls.create!(
        call_sid: "show-family-002", from_number: "+393331110005", status: :legit,
        external_lookup_meta: { "policy" => "screen", "contact_id" => 5, "via" => "own", "origin" => "family",
                                "groups" => [ "Family" ], "name" => "Zia Carla" }
      )

      get admin_call_url(call)
      assert_response :success
      assert_select ".badge", text: "A family member's address book"
    end

    test "show marks a number found in a family member's address book" do
      call = @tenant.calls.create!(
        call_sid: "show-family-001", from_number: "+393331110004", status: :legit,
        external_lookup_meta: { "policy" => "screen", "via" => "family", "family_member" => "giulia",
                                "name" => "Zia Carla" }
      )

      get admin_call_url(call)
      assert_response :success
      assert_select ".badge", text: "A family member's address book"
      assert_match "giulia", @response.body
      assert_no_match "Added automatically", @response.body
    end

    test "show keeps the provenance marker when the matched entry carries no policy" do
      call = @tenant.calls.create!(
        call_sid: "show-origin-002", from_number: "+393331110005", status: :legit,
        external_lookup_meta: { "via" => "own", "origin" => "caller", "name" => "Idraulico Bianchi" }
      )

      get admin_call_url(call)
      assert_response :success
      assert_match "Added automatically · unverified", @response.body
    end

    test "show renders a call with no classification and no railsdav snapshot" do
      call = @tenant.calls.create!(
        call_sid: "show-plain-001", from_number: "+393331110006", status: :completed
      )

      get admin_call_url(call)
      assert_response :success
      assert_no_match "Stated name", @response.body
      assert_no_match "Stated organisation", @response.body
      assert_no_match "Added automatically", @response.body
      assert_no_match "A family member", @response.body
    end

    test "another tenant's call is not visible to the current tenant" do
      other = tenants(:other)
      foreign_call = other.calls.create!(
        call_sid: "foreign-call-001", from_number: "+393880000000", status: :completed
      )
      get admin_call_url(foreign_call)
      assert_response :not_found
      get admin_calls_url
      assert_no_match foreign_call.from_number, @response.body
    end

    test "another tenant's contact-creating action operates only on the current tenant" do
      other_tenant = tenants(:other)
      _foreign_contact = other_tenant.contacts.create!(phone: "+393881111111")
      call = calls(:screening)  # belongs to default tenant
      post block_number_admin_call_url(call)
      created_for_default = @tenant.contacts.find_by(phone: call.from_number)
      assert created_for_default, "block_number must create the contact under current_tenant"
    end

    test "search finds a call by contact name or by either transcript, once" do
      { "mario ros" => :legit_completed, "pranzo di domenica" => :legit_completed,
        "special offer" => :spam_completed }.each do |query, fixture|
        get admin_calls_url(q: query)
        assert_select "tbody tr", count: 1
        assert_select "tbody a[href=?]", admin_call_path(calls(fixture))
      end
    end

    test "search still finds a call that has no contact" do
      call = @tenant.calls.create!(call_sid: "search-orphan", from_number: "+393337770001", status: :completed,
                                   voicemail_transcript: "Chiamo per la caldaia")
      [ "7770001", "caldaia" ].each do |query|
        get admin_calls_url(q: query)
        assert_select "tbody a[href=?]", admin_call_path(call)
      end
    end

    test "search does not reach another tenant's contacts or transcripts" do
      other = tenants(:other)
      contact = other.contacts.create!(phone: "+393337770002", name: "Zebedeo Neri")
      other.calls.create!(call_sid: "search-foreign", from_number: contact.phone, contact: contact, status: :completed,
                          screening_transcript: "parola segreta", voicemail_transcript: "altra parola segreta")
      [ "Zebedeo", "segreta", "7770002" ].each do |query|
        get admin_calls_url(q: query)
        assert_select "tbody tr", count: 0
      end
    end

    test "search combines with the status filter and takes a percent sign literally" do
      sale = @tenant.calls.create!(call_sid: "search-pct-1", from_number: "+393337770003", status: :spam,
                                   screening_transcript: "sconto 100% garantito")
      @tenant.calls.create!(call_sid: "search-pct-2", from_number: "+393337770004", status: :spam,
                            screening_transcript: "sconto 1000 euro")
      get admin_calls_url(q: "100%")
      assert_select "tbody tr", count: 1
      assert_select "tbody a[href=?]", admin_call_path(sale)

      get admin_calls_url(q: "100%", status: "legit")
      assert_select "tbody tr", count: 0
    end

    test "pagination keeps the search" do
      26.times { |n| @tenant.calls.create!(call_sid: "page-#{n}", from_number: "+393336660#{100 + n}", status: :spam) }
      get admin_calls_url(q: "333666", status: "spam")
      assert_select "a[rel=next]" do |links|
        get links.first["href"]
      end
      assert_select "tbody tr", count: 1
    end

    test "the Italian console has Italian calls pages and flashes" do
      @tenant.update!(admin_locale: "it")
      get admin_calls_url
      assert_response :success
      assert_select "h1", "Chiamate"
      assert_select "th", text: /\A(Time|From|Status|Screening|Voicemail|Duration|Confidence)\z/, count: 0
      assert_select "select[name=status] option[value=legit]", "Legittima"

      call = @tenant.calls.create!(
        call_sid: "italian-show", from_number: "+393331110009", status: :spam, spam_global: true,
        duration_seconds: 12, billable_seconds: 60, screening_transcript: "Offerta", voicemail_transcript: "Messaggio",
        recording_local_path: "/tmp/x.wav", ai_classification_source: "llm", moonshot_tokens_in: 10, moonshot_tokens_out: 5,
        ai_classification: { "classification" => "spam", "confidence" => 0.9, "reason" => "vendita",
                             "caller_name" => "Mario", "caller_org" => "ACME" },
        external_lookup_meta: { "policy" => "screen", "via" => "family", "origin" => "caller",
                                "spam_metadata" => { "report_count" => 1, "source" => "x", "notes" => "y" } }
      )
      get admin_call_url(call)
      assert_response :success
      assert_select "h1", "Dettaglio chiamata"
      assert_match "1 segnalazione", @response.body
      assert_no_match(/Call Detail|Screening Transcript|AI Classification|Voicemail Transcript|Stated name|>Cost<|>Recording<|Mark Legit|Whitelist Number|Block Number|>Back</, @response.body)

      post mark_legit_admin_call_url(call)
      assert_equal "Chiamata segnata come legittima.", flash[:notice]
    end

    test "trusting a number confirms in the console language" do
      post whitelist_number_admin_call_url(calls(:screening))
      assert_equal "Number +393331111111 added to trusted contacts.", flash[:notice]
    end
  end
end
