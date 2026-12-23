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

    test "blocking from a call blocks the number, marks the call as spam and shares it when the user opted in" do
      @tenant.update!(auto_report_spam_globally: true)
      call = calls(:screening)
      contacts(:unknown).update!(whitelisted: true)

      assert_enqueued_with(job: ReportSpamGloballyJob, args: [ call.id ]) do
        post call_policy_admin_call_url(call), params: { policy: "block" }
      end
      assert_redirected_to admin_call_path(call)
      assert_equal "Done. When they call: Block.", flash[:notice]
      assert_equal "spam", call.reload.status

      contact = contacts(:unknown).reload
      assert contact.blacklisted
      refute contact.whitelisted
      # The classifier learns from entries whose subject is the call.
      log = AuditLog.find_by!(action: "block_number", subject_type: "Call", subject_id: call.id)
      assert_equal @tenant.id, log.actor_id
    end

    test "blocking from the page of a call that is ringing ends it" do
      call = calls(:screening)
      call.update!(flow_state: "transfer_dialing", status: :legit, call_control_id: "v3:live")
      hangup = stub_request(:post, "https://api.telnyx.com/v2/calls/v3:live/actions/hangup").to_return(status: 200, body: "{}")
      post call_policy_admin_call_url(call), params: { policy: "block" }
      assert_requested hangup, times: 1
      assert_equal %w[done spam], [ call.reload.flow_state, call.status ]
    end

    test "letting a caller through from a call trusts the number and leaves the call's status alone" do
      call = calls(:screening)
      contacts(:unknown).update!(blacklisted: true)

      post call_policy_admin_call_url(call), params: { policy: "allow" }

      contact = contacts(:unknown).reload
      assert contact.whitelisted
      refute contact.blacklisted
      assert_equal "screening", call.reload.status
      assert AuditLog.exists?(action: "whitelist_number", subject_type: "Call", subject_id: call.id)
    end

    test "a withheld caller gets no choices, since one would apply to every withheld caller" do
      call = @tenant.calls.create!(call_sid: "anon-list-1", from_number: "anonymous", status: :uncertain)

      assert_no_difference -> { @tenant.contacts.count } do
        post call_policy_admin_call_url(call), params: { policy: "block" }
      end
      assert_redirected_to admin_call_path(call)
      assert_match(/withheld or not valid/, flash[:alert])
      assert_equal "uncertain", call.reload.status

      get admin_call_url(call)
      assert_response :success
      assert_select "form[action=?]", call_policy_admin_call_path(call), count: 0
      assert_select "form[action=?]", mark_spam_admin_call_path(call)
    end

    test "an unknown choice changes nothing" do
      call = calls(:screening)
      assert_no_difference -> { AuditLog.count } do
        post call_policy_admin_call_url(call), params: { policy: "destroy" }
        post call_policy_admin_call_url(call), params: { policy: { a: "block" } }
        post call_policy_admin_call_url(call)
      end
      assert_equal "There is no such choice.", flash[:alert]
      assert_equal "screening", call.reload.status
    end

    test "another tenant's call cannot be used to set a choice" do
      foreign = tenants(:other).calls.create!(call_sid: "foreign-policy", from_number: "+393331111111", status: :completed)
      post call_policy_admin_call_url(foreign), params: { policy: "block" }
      assert_response :not_found
      assert_equal "completed", foreign.reload.status
      refute contacts(:other_unknown).reload.blacklisted
      refute contacts(:unknown).reload.blacklisted
    end

    test "the call page shows a number blocked by hand even when the call has no contact" do
      call = @tenant.calls.create!(call_sid: "orphan-blocked", from_number: contacts(:spammer).phone, status: :spam)
      get admin_call_url(call)
      assert_select "button[aria-pressed=true]", count: 1 do
        assert_select "strong", "Block"
      end
    end

    test "the call page reads the present choice from the address book" do
      with_railsdav do
        stub_request(:get, "http://railsdav.test:3000/api/contact_lookup").with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { match: true, name: "Mario Rossi", policy: "allow", policy_source: "group", policy_group: "Family",
                  addressbook: "Contacts", contact_id: 5, via: "own", origin: nil,
                  contact_url: "https://dav.example.com/contacts/5" }.to_json
        )
        get admin_call_url(calls(:legit_completed))
      end
      assert_response :success
      assert_select "button[aria-pressed=true] strong", "Let through"
      assert_select ".policy-source", /Family/
      assert_select "a[href=?]", "https://dav.example.com/contacts/5", text: "Open in address book"
    end

    test "the call page still works when the address book does not answer" do
      with_railsdav do
        stub_request(:get, "http://railsdav.test:3000/api/contact_lookup").with(query: hash_including({})).to_timeout
        get admin_call_url(calls(:spam_completed))
      end
      assert_response :success
      assert_select "button[aria-pressed=true] strong", "Block"
      assert_select ".policy-source", /not answering/
    end

    test "the call page explains why the call went the way it did, and says nothing for old calls" do
      call = calls(:legit_completed)
      get admin_call_url(call)
      assert_select "h3", text: "Why it went this way", count: 0

      call.update!(routing: { "disposition" => "voicemail", "basis" => "contact", "ring_skip" => "diverts_everything" })
      get admin_call_url(call)
      assert_select "h3", text: "Why it went this way"
      assert_select "p", text: "The call went to voicemail because your phone diverts every call. “Let through” applies to this contact."
    end

    test "calls from before this version open in both languages" do
      calls = [
        { from_number: nil, status: :failed },
        { from_number: "anonymous", status: :unknown },
        { from_number: "4242", status: :initiated },
        { status: :spam, ai_classification_source: "blacklist",
          ai_classification: { "classification" => "spam", "confidence" => 1.0, "reason" => "x" } },
        { status: :legit, external_lookup_meta: { "policy" => "allow", "addressbook" => "Contacts", "contact_id" => 3 } },
        { status: :uncertain, spam_global: true, external_lookup_meta: { "spam_metadata" => nil } },
        { status: :uncertain, external_lookup_meta: { "origin" => "caller", "name" => nil } },
        { status: :completed, routing: {} }
      ].each_with_index.map do |attributes, i|
        @tenant.calls.create!(call_sid: "old-#{i}", from_number: "+393331234567", flow_state: "done", **attributes)
      end

      %w[it en].each do |locale|
        @tenant.update!(admin_locale: locale)
        calls.each do |call|
          get admin_call_url(call)
          assert_response :success, "#{call.call_sid} #{locale}"
        end
      end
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
      assert_select "#main section p", text: "Introduced themselves as: Mario Rossi — BRT Corriere"
    end

    test "a call rejected only for coming too often is not called spam" do
      call = @tenant.calls.create!(
        call_sid: "show-burst-001", from_number: "+393331110077", status: :spam, flow_state: "done",
        ai_classification_source: "rate_limit", routing: { "disposition" => "spam" },
        ai_classification: { "classification" => "spam", "confidence" => 1.0, "reason" => "Rate limited" }
      )
      withheld = call.dup.tap { |other| other.update!(call_sid: "show-burst-002", from_number: "anonymous") }

      { admin_call_url(call) => "Calls too often", admin_call_url(withheld) => "Too many calls",
        admin_calls_url(q: call.from_number) => "Calls too often" }.each do |url, label|
        get url
        assert_select "#main .badge", text: label
        assert_select "#main .badge-spam", count: 0
        assert_select "#main", text: /Rate limited|100%/, count: 0
      end
      get admin_root_url
      assert_select "#main .badge", text: "Calls too often"
      assert_no_match "Rate limited", @response.body

      # With a verdict from before it is a spammer who keeps trying.
      call.dup.update!(call_sid: "show-burst-000", ai_classification_source: "llm", created_at: 1.day.ago)
      get admin_call_url(call)
      assert_select "#main .badge-spam", text: "spam"
    end

    test "a call the assistant could not assess says so, with the error among the technical data" do
      call = @tenant.calls.create!(
        call_sid: "show-error-001", from_number: "+393331110078", status: :uncertain, flow_state: "done",
        ai_classification: { "classification" => "uncertain", "confidence" => 0.0, "reason" => "LLM timeout", "error" => true }
      )
      get admin_call_url(call)
      assert_select ".card p", text: "The assistant could not assess this call."
      assert_select ".card:not(#call-technical)", text: /LLM timeout|0%/, count: 0
      assert_select "#call-technical dd", text: "LLM timeout"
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
      assert_no_match "Introduced themselves", @response.body
      assert_no_match "Added automatically", @response.body
      assert_no_match "A family member", @response.body
    end

    test "show answers who, what and how to reply before anything technical" do
      call = @tenant.calls.create!(
        call_sid: "show-order-001", from_number: contacts(:regular).phone, contact: contacts(:regular),
        status: :legit, flow_state: "done", recording_url: "https://s3.amazonaws.com/telephony-recorder/abc.wav",
        screening_transcript: "Sono qui sotto con il pacco", voicemail_transcript: "Sono qui sotto con il pacco",
        ai_classification: { "classification" => "legit", "confidence" => 0.8, "reason" => "ok",
                             "summary" => "Il corriere aspetta al cancello." }
      )
      get admin_call_url(call)
      assert_response :success
      assert_select "h1", contacts(:regular).name

      parts = [ "<h1>", "Il corriere aspetta al cancello.", "<audio", "btn btn-primary", "Sono qui sotto con il pacco",
                "call-policy-heading", "id=\"call-technical\"", "show-order-001" ]
      main = @response.body[@response.body.index("<h1>")..]
      positions = parts.map { |part| main.index(part) }
      assert_equal positions.compact.sort, positions, parts.zip(positions).inspect
      assert_equal 1, main.scan("Sono qui sotto con il pacco").size
      assert_select "details#call-technical:not([open])"
      assert_select "a[href=?]", "https://wa.me/#{call.from_number.delete("+")}"
    end

    test "a message whose audio got lost offers no player, download or deletion date" do
      call = calls(:legit_completed)
      lost = { recording_url: "https://s3.amazonaws.com/telephony-recorder/abc.wav", recording_local_path: nil,
               screening_transcript: nil, voicemail_transcript: nil, notified_at: Time.current }
      %i[failed completed].each do |status|
        call.update!(**lost, status: status)
        get admin_call_url(call)
        assert_select "#main section", text: /the recording was lost/
        assert_select "audio, a[href*='download=1']", count: 0
        assert_select "#main section", text: /will be deleted on/, count: 0
      end

      # Still being fetched: nobody has given up on it.
      call.update!(notified_at: nil)
      get admin_call_url(call)
      assert_select "audio"
    end

    test "a call still going on is not said to be without a message" do
      call = calls(:screening)
      get admin_call_url(call)
      assert_select "#main section", text: /No message\./, count: 0
      call.update!(status: :unknown, flow_state: "done")
      get admin_call_url(call)
      assert_select "#main section", text: /No message\./
    end

    test "keeping a call and letting it go again" do
      call = calls(:legit_completed)
      get admin_call_url(call)
      assert_select "section", text: /will be deleted on/

      post keep_admin_call_url(call)
      assert_redirected_to admin_call_path(call)
      assert call.reload.kept_at
      get admin_call_url(call)
      assert_select "section", text: /You are keeping it/

      post keep_admin_call_url(call, undo: 1)
      assert_nil call.reload.kept_at
    end

    test "deleting a call leads back to the list; one still going on stays" do
      call = calls(:legit_completed)
      get admin_call_url(call)
      assert_select "form[action=?] input[name=_method][value=delete]", admin_call_path(call)
      delete admin_call_url(call)
      assert_redirected_to admin_calls_path
      refute Call.exists?(call.id)

      live = calls(:screening)
      get admin_call_url(live)
      assert_select "form[action=?] input[name=_method][value=delete]", admin_call_path(live), count: 0
      delete admin_call_url(live)
      assert_redirected_to admin_call_path(live)
      assert_match(/still going on/, flash[:alert])
      assert Call.exists?(live.id)
    end

    test "another owner's call can be neither kept nor deleted" do
      foreign = tenants(:other).calls.create!(call_sid: "foreign-delete", from_number: "+393880000001",
                                              status: :completed, flow_state: "done")
      delete admin_call_url(foreign)
      assert_response :not_found
      post keep_admin_call_url(foreign)
      assert_response :not_found
      assert_nil foreign.reload.kept_at
    end

    test "the pages with statistics open after a call with a verdict was deleted" do
      call = calls(:legit_completed)
      call.update!(ai_classification_source: "llm", ai_classification: { "classification" => "legit" })
      post mark_spam_admin_call_url(call)
      delete admin_call_url(call)
      [ admin_root_url, admin_calls_url, admin_costs_url, admin_contacts_url ].each do |url|
        get url
        assert_response :success
      end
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
      @tenant.contacts.where(phone: call.from_number).destroy_all
      post call_policy_admin_call_url(call), params: { policy: "block" }
      assert @tenant.contacts.find_by(phone: call.from_number)&.blacklisted
      refute contacts(:other_unknown).reload.blacklisted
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
      assert_select "h1", "+393331110009"
      assert_select "details summary", "Dati tecnici e costi"
      assert_match "1 segnalazione", @response.body
      assert_no_match(/Call Detail|Screening Transcript|AI Classification|Voicemail Transcript|Introduced themselves|>Cost<|>Recording<|Mark Legit|Whitelist Number|Block Number|>Back</, @response.body)

      post mark_legit_admin_call_url(call)
      assert_equal "Chiamata segnata come legittima.", flash[:notice]
    end

    test "a choice confirms in the console language" do
      @tenant.update!(admin_locale: "it")
      post call_policy_admin_call_url(calls(:screening)), params: { policy: "allow" }
      assert_equal "Fatto. Quando chiama: Fallo passare.", flash[:notice]
    end

    private

    def with_railsdav
      previous = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
      ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
      ENV["RAILSDAV_API_TOKEN"] = "tok"
      yield
    ensure
      ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = previous
    end
  end
end
