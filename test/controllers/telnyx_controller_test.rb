require "test_helper"

# Voice API event-driven dispatcher tests. Each call.* event is sent to
# /telnyx/voice as JSON; the controller verifies the signature, persists
# Call.flow_state, and POSTs commands back to Telnyx via CallControlClient.
#
# Speech transcription happens in ScreeningJob (which is enqueued from
# call.recording.saved). Classification logic lives there; this file only
# verifies the controller orchestrates the right Voice API commands.
class TelnyxControllerTest < ActionDispatch::IntegrationTest
  setup do
    @token  = ENV.fetch("WEBHOOK_TOKEN")
    @tenant = tenants(:default)
    @tenant.update!(spam_sensitivity: 0.5,
                    forward_back_number: nil,
                    railsdav_username: "default",
                    mobile_number: "+393990000001")
    # The push sent while the operator's phone rings goes out from the webhook.
    @push_stub = stub_request(:post, %r{\Ahttp://ntfy\.test/})
  end

  # Not the number the test calls are diverted from: ringing that one again
  # would be pointless and is skipped.
  RING_TO      = "+393990000009"
  CCID         = "v3:test-call-control-id-1"
  TENANT_TO    = "+390123456789"   # default tenant fixture mobile_number is +390123456789
  CALLER_FROM  = "+393335551234"

  # === Authentication ===

  test "rejects unsigned request without fallback token" do
    post telnyx_voice_url, params: {}.to_json, headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
  end

  test "fallback token (?token=) authenticates an otherwise-unsigned webhook" do
    post telnyx_voice_url(token: @token), params: event_envelope("call.unknown.foo").to_json,
         headers: { "Content-Type" => "application/json" }
    assert_response :success
  end

  test "the ?token= fallback is off unless it was asked for" do
    ENV.delete("WEBHOOK_TOKEN_FALLBACK")
    post telnyx_voice_url(token: @token), params: event_envelope("call.unknown.foo").to_json,
         headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
  ensure
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "1"
  end

  test "a synthetic-token event is honoured only for the e2e tenant" do
    ENV["SYNTHETIC_WEBHOOK_TOKEN"] = "syn-test-token"
    ENV["WEBHOOK_TOKEN_FALLBACK"]  = "0"
    ENV["E2E_TENANT_SLUG"]         = "other"
    stub_action(CCID, :answer)
    stub_action("v3:syn-other-1", :answer)

    # A call for the default tenant: accepted (200) but not acted on.
    assert_no_difference -> { Call.count } do
      post telnyx_voice_url(synthetic_token: "syn-test-token"),
           params: initiated_payload(history_info: history_info_for(@tenant.mobile_number)).to_json,
           headers: { "Content-Type" => "application/json" }
    end
    assert_response :success

    # An existing call of the default tenant cannot be driven either.
    call = seed_call(flow_state: "screening_recording", contact: contacts(:regular))
    post telnyx_voice_url(synthetic_token: "syn-test-token"),
         params: event_envelope("call.hangup").to_json, headers: { "Content-Type" => "application/json" }
    assert_equal "screening_recording", call.reload.flow_state

    # The e2e tenant's own number works as before.
    other = tenants(:other)
    assert_difference -> { other.calls.count }, 1 do
      post telnyx_voice_url(synthetic_token: "syn-test-token"),
           params: initiated_payload(history_info: history_info_for(other.mobile_number)).to_json
                     .sub(CCID, "v3:syn-other-1"),
           headers: { "Content-Type" => "application/json" }
    end
  ensure
    ENV.delete("SYNTHETIC_WEBHOOK_TOKEN")
    ENV.delete("E2E_TENANT_SLUG")
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "1"
  end

  test "synthetic token (?synthetic_token=) authenticates when SYNTHETIC_WEBHOOK_TOKEN is set" do
    ENV["SYNTHETIC_WEBHOOK_TOKEN"] = "syn-test-token"
    ENV["WEBHOOK_TOKEN_FALLBACK"]  = "0"  # ensure fallback is OFF
    post telnyx_voice_url(synthetic_token: "syn-test-token"),
         params: event_envelope("call.unknown.foo").to_json,
         headers: { "Content-Type" => "application/json" }
    assert_response :success
  ensure
    ENV.delete("SYNTHETIC_WEBHOOK_TOKEN")
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "1"
  end

  test "synthetic token rejected when env var is unset" do
    ENV.delete("SYNTHETIC_WEBHOOK_TOKEN")
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "0"
    post telnyx_voice_url(synthetic_token: "anything"),
         params: event_envelope("call.unknown.foo").to_json,
         headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
  ensure
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "1"
  end

  test "synthetic token mismatch is rejected" do
    ENV["SYNTHETIC_WEBHOOK_TOKEN"] = "syn-test-token"
    ENV["WEBHOOK_TOKEN_FALLBACK"]  = "0"
    post telnyx_voice_url(synthetic_token: "wrong-token"),
         params: event_envelope("call.unknown.foo").to_json,
         headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
  ensure
    ENV.delete("SYNTHETIC_WEBHOOK_TOKEN")
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "1"
  end

  test "Ed25519 signature path authenticates the webhook" do
    private_key = OpenSSL::PKey.generate_key("ED25519")
    ENV["TELNYX_PUBLIC_KEY"] = Base64.strict_encode64(private_key.raw_public_key)
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "0"

    body = event_envelope("call.unknown.foo").to_json
    timestamp = Time.now.to_i.to_s
    signing_input = "#{timestamp}|#{body}"
    signature = Base64.strict_encode64(private_key.sign(nil, signing_input))

    post telnyx_voice_url, params: body, headers: {
      "Content-Type" => "application/json",
      "Telnyx-Signature-Ed25519" => signature,
      "Telnyx-Timestamp" => timestamp
    }
    assert_response :success
  ensure
    ENV.delete("TELNYX_PUBLIC_KEY")
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "1"
  end

  test "tampered signature is rejected" do
    private_key = OpenSSL::PKey.generate_key("ED25519")
    ENV["TELNYX_PUBLIC_KEY"] = Base64.strict_encode64(private_key.raw_public_key)
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "0"

    body = event_envelope("call.unknown.foo").to_json
    timestamp = Time.now.to_i.to_s
    signature = Base64.strict_encode64(private_key.sign(nil, "DIFFERENT|#{body}"))

    post telnyx_voice_url, params: body, headers: {
      "Content-Type" => "application/json",
      "Telnyx-Signature-Ed25519" => signature,
      "Telnyx-Timestamp" => timestamp
    }
    assert_response :unauthorized
  ensure
    ENV.delete("TELNYX_PUBLIC_KEY")
    ENV["WEBHOOK_TOKEN_FALLBACK"] = "1"
  end

  # === call.initiated → tenant resolution ===

  test "call.initiated answers and persists Call attributed to default tenant via History-Info" do
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_response :success
    assert_requested answer_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal @tenant.id, call.tenant_id
    assert_equal "answered", call.flow_state
    refute call.unattributed
  end

  test "call.initiated falls back to default tenant when History-Info is missing → unattributed flag set" do
    other = tenants(:other)
    other.update!(default_tenant: false)
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: nil)

    assert_requested answer_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal @tenant.id, call.tenant_id  # default
    assert call.unattributed, "absent History-Info → unattributed"
  end

  test "call.initiated routes by Tenant.dedicated_number when set (B1 path)" do
    other = tenants(:other)
    other.update!(dedicated_number: "+390999000111")
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(to: "+390999000111", history_info: nil)

    assert_requested answer_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal other.id, call.tenant_id
    refute call.unattributed
  end

  test "call.initiated retries idempotently — same call_control_id does not duplicate" do
    answer_stub = stub_action(CCID, :answer)
    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    assert_difference -> { Call.count }, 0 do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_requested answer_stub, at_least_times: 1
  end

  test "duplicate call.initiated after the call advanced does not regress the FSM or re-answer" do
    answer_stub = stub_action(CCID, :answer)
    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    assert_requested answer_stub, times: 1

    call = Call.find_by!(call_control_id: CCID)
    call.update!(status: :spam, flow_state: "done")

    assert_no_difference -> { Call.count } do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_response :success
    call.reload
    assert_equal "done", call.flow_state, "duplicate delivery must not regress flow_state"
    assert_equal "spam", call.status, "duplicate delivery must not regress status"
    assert_requested answer_stub, times: 1  # not re-issued
  end

  test "duplicate call.initiated does not double-count the matched rule" do
    rule = @tenant.rules.create!(rule_type: :prefix, action: :block, value: "+39333", active: true)
    stub_action(CCID, :reject)

    2.times { post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number)) }

    assert_equal 1, rule.reload.hit_count
  end

  # === call.initiated → rejected calls don't grow Contact rows ===

  test "rejected call from an unknown number does not auto-create a Contact" do
    @tenant.rules.create!(rule_type: :prefix, action: :block, value: "+39333", active: true)
    reject_stub = stub_action(CCID, :reject)

    assert_no_difference -> { Contact.count } do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_requested reject_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "spam", call.status
    assert_nil call.contact
  end

  test "rejected blacklisted caller keeps its operator-curated Contact" do
    contact = @tenant.contacts.create!(phone: CALLER_FROM, blacklisted: true)
    stub_action(CCID, :reject)

    assert_no_difference -> { Contact.count } do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_equal contact, Call.find_by!(call_control_id: CCID).contact
    assert contact.reload.last_called_at.present?
  end

  test "answered call still auto-creates a Contact" do
    stub_action(CCID, :answer)

    assert_difference -> { Contact.count }, 1 do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_equal CALLER_FROM, Call.find_by!(call_control_id: CCID).contact.phone
  end

  # === call.initiated → rate-limit boundary ===

  test "rate limit allows the call at exactly limit-1 prior calls in the window" do
    @tenant.update!(max_calls_per_caller_per_day: 2)
    contact = @tenant.contacts.create!(phone: CALLER_FROM)
    @tenant.calls.create!(contact: contact, from_number: CALLER_FROM, status: :screening)
    answer_stub = stub_action(CCID, :answer)
    reject_stub = stub_action(CCID, :reject)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested answer_stub
    assert_not_requested reject_stub
    assert_equal "screening", Call.find_by!(call_control_id: CCID).status
  end

  test "rate limit rejects the call at exactly limit prior calls in the window" do
    @tenant.update!(max_calls_per_caller_per_day: 2)
    contact = @tenant.contacts.create!(phone: CALLER_FROM)
    2.times { @tenant.calls.create!(contact: contact, from_number: CALLER_FROM, status: :screening) }
    reject_stub = stub_action(CCID, :reject)
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested reject_stub
    assert_not_requested answer_stub
    assert_equal "rate_limit", Call.find_by!(call_control_id: CCID).ai_classification_source
  end

  test "a global-spam number with no contact stops being answered once it reaches the limit" do
    @tenant.update!(spam_response_mode: "time_waster", max_calls_per_caller_per_day: 3)
    with_railsdav_env do
      stub_request(:get, "http://railsdav.test:3000/api/contact_lookup")
        .with(query: { phone: CALLER_FROM, username: "default" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { match: false, spam_global: true, spam_metadata: { source: "feed", report_count: 9 } }.to_json)

      ccids = Array.new(4) { |i| "v3:burst-#{i}" }
      ccids.each do |ccid|
        stub_action(ccid, :answer)
        stub_action(ccid, :reject)
        event = initiated_payload(history_info: history_info_for(@tenant.mobile_number))
        event["data"]["payload"]["call_control_id"] = ccid
        post_event event
      end

      assert_nil @tenant.contacts.find_by(phone: CALLER_FROM)
      calls = ccids.map { |ccid| Call.find_by!(call_control_id: ccid) }
      assert_equal %w[spam_db_global spam_db_global spam_db_global rate_limit], calls.map(&:ai_classification_source)
      assert_equal %w[troll_playing troll_playing troll_playing done], calls.map(&:flow_state)
      assert_requested :post, "https://api.telnyx.com/v2/calls/#{ccids.last}/actions/reject"
      assert_not_requested :post, "https://api.telnyx.com/v2/calls/#{ccids.last}/actions/answer"
    end
  end

  # === call.initiated → policy branches ===

  test "blacklisted contact triggers reject + no answer command" do
    @tenant.contacts.create!(phone: CALLER_FROM, blacklisted: true)
    reject_stub = stub_action(CCID, :reject)
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested reject_stub
    assert_not_requested answer_stub
    assert_equal "spam", Call.find_by!(call_control_id: CCID).status
  end

  test "whitelisted contact triggers transfer to tenant.forward_back_number" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    transfer_stub = stub_action(CCID, :transfer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested transfer_stub
    assert_equal "legit", Call.find_by!(call_control_id: CCID).status
  end

  test "without a forward number a trusted caller goes to the tenant's mobile, not to the operator's FORWARD_NUMBER" do
    @tenant.update!(forward_back_number: nil, mobile_number: "+393990000002")
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    prev_forward = ENV["FORWARD_NUMBER"]
    ENV["FORWARD_NUMBER"] = "+393990000009"
    stub_action(CCID, :transfer)

    post_event initiated_payload

    assert_requested :post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/transfer",
                     body: hash_including("to" => "+393990000002")
  ensure
    ENV["FORWARD_NUMBER"] = prev_forward
  end

  test "an allowed call is reported to railsdav once, when somebody answers it" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    stub_action(CCID, :transfer)

    with_railsdav_env do
      stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
        status: 200, headers: { "Content-Type" => "application/json" }, body: { match: false }.to_json
      )
      assert_no_enqueued_jobs only: RailsdavCallEventJob do
        post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
      end
      call = Call.find_by!(call_control_id: CCID)
      assert_enqueued_jobs 1, only: RailsdavCallEventJob do
        post_event dialled_leg_event("call.answered", call)
        post_event event_envelope("call.bridged")
        post_event event_envelope("call.hangup")
      end
      assert_equal "legit", call.reload.status
    end
  end

  test "a stranger who hangs up while the phone rings is reported as unknown, never as legit" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.update_columns(call_mode: "open", call_mode_until: nil)
    stub_action(CCID, :transfer)

    with_railsdav_env do
      stub_railsdav_unknown(CALLER_FROM, spam_global: false)
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
      assert_no_enqueued_jobs only: RailsdavCallEventJob

      call = Call.find_by!(call_control_id: CCID)
      assert_enqueued_jobs 1, only: RailsdavCallEventJob do
        post_event event_envelope("call.hangup")
        post_event dialled_leg_event("call.hangup", call)
      end
      assert_equal "unknown", call.reload.status
    end
  end

  test "an allowed call that falls to voicemail is not reported until the recording arrives" do
    @tenant.update!(forward_back_number: nil, mobile_number: nil)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    stub_action(CCID, :answer)
    prev_forward = ENV["FORWARD_NUMBER"]
    ENV["FORWARD_NUMBER"] = nil

    with_railsdav_env do
      stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
        status: 200, headers: { "Content-Type" => "application/json" }, body: { match: false }.to_json
      )
      assert_no_enqueued_jobs only: RailsdavCallEventJob do
        post_event initiated_payload
      end
    end
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "recording", call.status
    assert_equal "no_target", call.ring_skip
  ensure
    ENV["FORWARD_NUMBER"] = prev_forward
  end

  test "tenant rule action_block rejects and notifies" do
    @tenant.rules.create!(rule_type: :prefix, action: :block, value: "+39333", active: true)
    reject_stub = stub_action(CCID, :reject)

    assert_enqueued_jobs 1, only: NotifyJob do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_requested reject_stub
  end

  # === Railsdav (centralized contacts) integration ===

  test "railsdav policy=block rejects without LLM and without a push" do
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "block", name: "Mario Spam", addressbook: "Family")
      reject_stub = stub_action(CCID, :reject)

      assert_no_enqueued_jobs only: NotifyJob do
        post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
      end
      assert_requested reject_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "spam", call.status
      assert_equal "spam", call.routing_disposition
      # Rejected callers don't earn a Contact row (pure growth); the railsdav
      # reputation snapshot on the Call still carries the central context.
      assert_nil call.contact
      assert_equal "Family", call.external_addressbook
    end
  end

  test "railsdav policy=allow transfers to forward_back_number" do
    @tenant.update!(forward_back_number: RING_TO)
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "allow", name: "Mama", addressbook: "Family")
      transfer_stub = stub_action(CCID, :transfer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested transfer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "legit", call.status
      assert_equal "Mama", call.contact.name
    end
  end

  test "railsdav policy=screen falls through to screening but enriches contact name" do
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "screen", name: "Acquaintance", addressbook: "Work")
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "screening", call.status
      assert_equal "Acquaintance", call.contact.name
    end
  end

  # === Spam-DB (cross-tenant) gate ===

  test "spam_global match in default silent mode → reject + spam_db_global source" do
    with_railsdav_env do
      stub_railsdav_unknown(CALLER_FROM, spam_global: true)
      reject_stub = stub_action(CCID, :reject)
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested reject_stub
      assert_not_requested answer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "spam", call.status
      assert_equal "spam_db_global", call.ai_classification_source
      assert_equal "done", call.flow_state
    end
  end

  test "a contact saved in the address book is screened even when the global spam list has the number" do
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "screen",
                    name: "Acquaintance", addressbook: "Work", spam_global: true)
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "screening", call.status
      assert call.spam_global?
    end
  end

  test "spam_global match in polite_disclose mode → answer + flow_state=spam_disclose_playing" do
    @tenant.update!(spam_response_mode: "polite_disclose")
    with_railsdav_env do
      stub_railsdav_unknown(CALLER_FROM, spam_global: true)
      answer_stub = stub_action(CCID, :answer)
      reject_stub = stub_action(CCID, :reject)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      assert_not_requested reject_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "spam_disclose_playing", call.flow_state
      assert_equal "spam", call.status
    end
  end

  test "spam_global match in time_waster mode → answer + flow_state=troll_playing" do
    @tenant.update!(spam_response_mode: "time_waster")
    with_railsdav_env do
      stub_railsdav_unknown(CALLER_FROM, spam_global: true)
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "troll_playing", call.flow_state
      assert_equal 0, call.troll_segment_index
    end
  end

  test "railsdav policy=allow OVERRIDES spam_global=true (operator allowlist wins)" do
    @tenant.update!(forward_back_number: RING_TO)
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "allow",
                    name: "Mama", addressbook: "Family",
                    spam_global: true)
      transfer_stub = stub_action(CCID, :transfer)
      reject_stub   = stub_action(CCID, :reject)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested transfer_stub
      assert_not_requested reject_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "legit", call.status
    end
  end

  test "local whitelist OVERRIDES spam_global=true (operator allowlist wins)" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    with_railsdav_env do
      stub_railsdav_unknown(CALLER_FROM, spam_global: true)
      transfer_stub = stub_action(CCID, :transfer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested transfer_stub
      assert_equal "legit", Call.find_by!(call_control_id: CCID).status
    end
  end

  test "rate-limit ALWAYS silent regardless of tenant.spam_response_mode (force_silent)" do
    @tenant.update!(spam_response_mode: "time_waster", max_calls_per_caller_per_day: 1)
    contact = @tenant.contacts.create!(phone: CALLER_FROM)
    # Two prior calls in the rate-limit window — third one trips the limiter.
    2.times { @tenant.calls.create!(contact: contact, from_number: CALLER_FROM, status: :spam) }
    reject_stub = stub_action(CCID, :reject)
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested reject_stub
    assert_not_requested answer_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "rate_limit", call.ai_classification_source
    assert_equal "done", call.flow_state
  end

  test "rule action_block ALWAYS silent regardless of tenant.spam_response_mode (force_silent)" do
    @tenant.update!(spam_response_mode: "time_waster")
    @tenant.rules.create!(rule_type: :prefix, action: :block, value: "+39333", active: true)
    reject_stub = stub_action(CCID, :reject)
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested reject_stub
    assert_not_requested answer_stub
    assert_equal "rule", Call.find_by!(call_control_id: CCID).ai_classification_source
  end

  test "blacklist preserves silent-no-notify (no NotifyJob enqueued)" do
    @tenant.contacts.create!(phone: CALLER_FROM, blacklisted: true)
    stub_action(CCID, :reject)

    assert_no_enqueued_jobs only: NotifyJob do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
  end

  test "call.answered in spam_disclose_playing → playback_start of spam_disclose phrase" do
    setup_pre_rendered_greeting("spam_disclose")
    seed_call(flow_state: "spam_disclose_playing", status: :spam)
    pb_stub = stub_action(CCID, :playback_start)

    post_event answered_payload

    assert_requested pb_stub
  ensure
    cleanup_greeting_files
  end

  test "playback.ended in spam_disclose_playing → hangup" do
    seed_call(flow_state: "spam_disclose_playing", status: :spam)
    hangup_stub = stub_action(CCID, :hangup)

    post_event event_envelope("call.playback.ended")

    assert_requested hangup_stub
    assert_equal "done", Call.find_by!(call_control_id: CCID).flow_state
  end

  test "playback.ended in troll_playing advances segment index" do
    seed_call(flow_state: "troll_playing", status: :spam, answered_at: 5.seconds.ago)
    setup_pre_rendered_greeting("troll_hold_loop")
    pb_stub = stub_action(CCID, :playback_start)

    post_event event_envelope("call.playback.ended")

    assert_requested pb_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal 1, call.troll_segment_index
    assert_equal "troll_playing", call.flow_state
  ensure
    cleanup_greeting_files
  end

  test "troll_playing hangs up when spam_troll_max_seconds elapsed" do
    @tenant.update!(spam_troll_max_seconds: 30)
    seed_call(flow_state: "troll_playing", status: :spam, answered_at: 60.seconds.ago)
    hangup_stub = stub_action(CCID, :hangup)

    post_event event_envelope("call.playback.ended")

    assert_requested hangup_stub
    assert_equal "done", Call.find_by!(call_control_id: CCID).flow_state
  end

  test "troll_playing hangs up at end of segment sequence" do
    seed_call(flow_state: "troll_playing", status: :spam,
              answered_at: 5.seconds.ago,
              troll_segment_index: TelnyxController::TROLL_SEGMENTS.size - 1)
    hangup_stub = stub_action(CCID, :hangup)

    post_event event_envelope("call.playback.ended")

    assert_requested hangup_stub
    assert_equal "done", Call.find_by!(call_control_id: CCID).flow_state
  end

  # === call.answered → playback_start (greeting only, no gather) ===

  test "call.answered with pre-rendered audio plays greeting via playback_start" do
    setup_pre_rendered_greeting(@tenant.greeting_variant)
    seed_call(flow_state: "answered")
    pb_stub = stub_action(CCID, :playback_start)

    post_event answered_payload

    assert_requested pb_stub
    assert_equal "screening_prompt_playing", Call.find_by!(call_control_id: CCID).reload.flow_state
  ensure
    cleanup_greeting_files
  end

  test "call.answered without pre-rendered audio falls back to TTS via speak" do
    # Clear greeting_voice so audio_url_for_voice short-circuits on
    # `voice.blank?` regardless of what WAVs exist on the host volume
    # under storage/greetings/. (Without this guard the test is order-
    # dependent: a previous test's setup_pre_rendered_greeting +
    # cleanup_greeting_files cycle nukes the real WAV, which we'd
    # otherwise pick up.)
    @tenant.update_columns(greeting_voice: nil)
    seed_call(flow_state: "answered")
    speak_stub = stub_action(CCID, :speak)

    post_event answered_payload

    assert_requested speak_stub
    assert_equal "screening_prompt_playing", Call.find_by!(call_control_id: CCID).reload.flow_state
  end

  # === call.playback.ended → record_start (caller's screening response) ===

  test "playback.ended in screening_prompt_playing → record_start with single-channel WAV + silence detection" do
    seed_call(flow_state: "screening_prompt_playing")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/record_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    post_event event_envelope("call.playback.ended")

    assert_equal "wav",    captured["format"]
    assert_equal "single", captured["channels"]
    assert_equal 30,       captured["max_length"]
    assert_equal 3,        captured["timeout_secs"], "silence detection (3s) cuts the recording short"
    assert_equal false,    captured["play_beep"]
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "screening_recording", call.flow_state
  end

  test "playback.ended honours the tenant's screening_speech_timeout setting" do
    @tenant.update!(screening_speech_timeout: "7")
    seed_call(flow_state: "screening_prompt_playing")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/record_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    post_event event_envelope("call.playback.ended")

    assert_equal 7, captured["timeout_secs"], "per-tenant speech timeout should drive silence detection"
  end

  test "speak.ended in screening_prompt_playing also triggers record_start (TTS-greeting fallback)" do
    seed_call(flow_state: "screening_prompt_playing")
    record_stub = stub_action(CCID, :record_start)

    post_event event_envelope("call.speak.ended")

    assert_requested record_stub
    assert_equal "screening_recording", Call.find_by!(call_control_id: CCID).flow_state
  end

  test "playback.ended in hanging_up_after_speak issues hangup" do
    seed_call(flow_state: "hanging_up_after_speak")
    hangup_stub = stub_action(CCID, :hangup)

    post_event event_envelope("call.playback.ended")

    assert_requested hangup_stub
    assert_equal "done", Call.find_by!(call_control_id: CCID).flow_state
  end

  # === call.recording.saved → ScreeningJob (or TranscribeRecordingJob for a voicemail) ===

  test "recording.saved in screening_recording → enqueue ScreeningJob + immediate goodbye" do
    seed_call(flow_state: "screening_recording")
    speak_stub = stub_action(CCID, :speak)  # no pre-rendered audio in test

    assert_enqueued_jobs 1, only: ScreeningJob do
      assert_enqueued_jobs 1, only: PersistRecordingJob do
        post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/abc.wav")
      end
    end
    # Controller plays a brief goodbye on the still-open leg so the caller
    # doesn't hear seconds of silence while Whisper runs.
    assert_requested speak_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "https://api.telnyx.com/v2/recordings/abc.wav", call.recording_url
    assert_equal "hanging_up_after_speak", call.flow_state
  end

  test "recording.saved with pre-rendered goodbye uses playback_start" do
    setup_pre_rendered_greeting("goodbye_spam")
    seed_call(flow_state: "screening_recording")
    pb_stub = stub_action(CCID, :playback_start)

    post_event recording_saved_payload(url: "https://x/a.wav")

    assert_requested pb_stub
    assert_equal "hanging_up_after_speak", Call.find_by!(call_control_id: CCID).flow_state
  ensure
    cleanup_greeting_files
  end

  test "recording.saved for a voicemail → enqueue TranscribeRecordingJob + hangup" do
    seed_call(flow_state: "recording")
    hangup_stub = stub_action(CCID, :hangup)

    assert_enqueued_jobs 1, only: TranscribeRecordingJob do
      assert_enqueued_jobs 1, only: PersistRecordingJob do
        post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/vm.wav")
      end
    end
    assert_requested hangup_stub
    assert_equal "completed", Call.find_by!(call_control_id: CCID).status
  end

  test "recording.saved is idempotent — duplicate webhook does not double-enqueue" do
    seed_call(flow_state: "screening_recording")
    stub_action(CCID, :speak)  # the immediate goodbye on first webhook

    assert_enqueued_jobs 1, only: ScreeningJob do
      assert_enqueued_jobs 1, only: PersistRecordingJob do
        post_event recording_saved_payload(url: "https://x/a.wav")
        post_event recording_saved_payload(url: "https://x/a.wav")
      end
    end
  end

  test "recording.saved with no URL is a no-op; a later delivery with the URL still wins" do
    # REL-3: a nil-URL delivery is ignored (nothing to process), so the later
    # delivery that carries the real URL still advances + enqueues exactly once,
    # and the URL is persisted (not lost).
    seed_call(flow_state: "screening_recording")
    stub_action(CCID, :speak)

    assert_enqueued_jobs 1, only: ScreeningJob do
      post_event recording_saved_payload(url: nil)
      post_event recording_saved_payload(url: "https://x/late.wav")
    end
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "hanging_up_after_speak", call.flow_state
    assert_equal "https://x/late.wav", call.recording_url, "the real URL must be persisted, not lost"
  end

  # === Multi-language: caller-language driven greeting + voice swap ===

  test "Italian caller (+39) gets the Italian greeting with the Italian voice" do
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "im_nicola")
    seed_call(flow_state: "answered")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339991111")
    post_event answered_payload

    assert_match %r{/im_nicola/}, captured["audio_url"]
  ensure
    cleanup_greeting_files
  end

  test "English caller (non-+39) gets the English greeting with the English voice equivalent" do
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "am_michael")
    seed_call(flow_state: "answered")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+14155551234")
    post_event answered_payload

    assert_match %r{/am_michael/}, captured["audio_url"]
  ensure
    cleanup_greeting_files
  end

  test "auto_detect_language=false pins greeting to tenant.greeting_language regardless of caller" do
    @tenant.update!(auto_detect_language: false, greeting_language: "it-IT")
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "im_nicola")
    seed_call(flow_state: "answered")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+14155551234")
    post_event answered_payload

    # Even though caller is non-+39, we play the Italian voice/text.
    assert_match %r{/im_nicola/}, captured["audio_url"]
  ensure
    cleanup_greeting_files
  end

  test "no pre-rendered audio → speak fallback uses the right text + locale per caller language" do
    seed_call(flow_state: "answered")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/speak")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+14155551234")
    post_event answered_payload

    assert_equal "en-US", captured["language"]
    assert_match(/Hi|Hello|busy/i, captured["payload"])
  end

  # === Round-robin voice rotation ===

  test "voice rotation cursor advances exactly once per call (greeting + goodbye both fire)" do
    @tenant.update!(
      voice_rotation_enabled: true,
      voice_rotation_voices:  "if_sara,im_nicola",
      voice_rotation_index:   0,
      auto_blacklist_threshold: nil  # don't trip during the recording branch
    )
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "if_sara")
    setup_pre_rendered_greeting("goodbye_spam",            voice: "if_sara")
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start").to_return(status: 200, body: "{}")
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/record_start").to_return(status: 200, body: "{}")
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/hangup").to_return(status: 200, body: "{}")

    # call.answered → play_greeting → cursor advances
    seed_call(flow_state: "answered")
    post_event answered_payload
    assert_equal 1, @tenant.reload.voice_rotation_index, "greeting should advance cursor by 1"

    # call.recording.saved → play_goodbye (in screening_recording flow_state)
    Call.find_by!(call_control_id: CCID).update!(flow_state: "screening_recording", recording_url: nil)
    post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/x.wav")

    # Cursor should NOT advance again — same call, voice cached on Call#selected_voice.
    assert_equal 1, @tenant.reload.voice_rotation_index, "goodbye should reuse picked voice; cursor stays at 1"

    call = Call.find_by!(call_control_id: CCID)
    assert_equal "if_sara", call.selected_voice
  ensure
    cleanup_greeting_files
  end

  test "voice_rotation_enabled cycles through voices across consecutive calls" do
    @tenant.update!(
      voice_rotation_enabled: true,
      voice_rotation_voices: "if_sara,im_nicola",
      voice_rotation_index: 0
    )
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "if_sara")
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "im_nicola")

    captured_urls = []
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured_urls << JSON.parse(req.body)["audio_url"]; true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    # First call → if_sara
    seed_call(flow_state: "answered")
    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339991111")
    post_event answered_payload
    Call.find_by!(call_control_id: CCID).destroy

    # Second call → im_nicola
    seed_call(flow_state: "answered")
    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339992222")
    post_event answered_payload
    Call.find_by!(call_control_id: CCID).destroy

    # Third call → if_sara (cycle wraps)
    seed_call(flow_state: "answered")
    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339993333")
    post_event answered_payload

    assert_equal 3, captured_urls.size
    assert_match %r{/if_sara/},   captured_urls[0]
    assert_match %r{/im_nicola/}, captured_urls[1]
    assert_match %r{/if_sara/},   captured_urls[2]
    assert_equal 3, @tenant.reload.voice_rotation_index
  ensure
    cleanup_greeting_files
  end

  test "voice_rotation_enabled with English caller swaps Italian voices to English" do
    @tenant.update!(
      voice_rotation_enabled: true,
      voice_rotation_voices: "if_sara",
      voice_rotation_index: 0
    )
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "af_heart")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: "{}")

    seed_call(flow_state: "answered")
    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+14155551234")
    post_event answered_payload

    assert_match %r{/af_heart/}, captured["audio_url"], "if_sara → af_heart for English caller"
  ensure
    cleanup_greeting_files
  end

  test "voice_rotation can include the cloned voice in the rotation list" do
    @tenant.update_columns(
      voice_sample_path: "tenant_#{@tenant.id}.wav",
      voice_clone_consent_at: Time.current,
      voice_clone_active: true,
      voice_clone_rendered_at: Time.current,
      voice_rotation_enabled: true,
      voice_rotation_voices: "#{@tenant.cloned_voice_dir},if_sara",
      voice_rotation_index: 0
    )
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: @tenant.cloned_voice_dir)
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "if_sara")
    captured_urls = []
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured_urls << JSON.parse(req.body)["audio_url"]; true }
      .to_return(status: 200, body: "{}")

    2.times do
      seed_call(flow_state: "answered")
      @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339994444")
      post_event answered_payload
      Call.find_by!(call_control_id: CCID).destroy
    end

    assert_match %r{/#{@tenant.cloned_voice_dir}/}, captured_urls[0]
    assert_match %r{/if_sara/}, captured_urls[1]
  ensure
    cleanup_greeting_files
  end

  test "voice_rotation falls through to clone or default when rotated voice has no rendered file" do
    # Use a unique test-only slug so we control which voice variants
    # have real files on disk (the production storage volume contains
    # WAVs for every catalog slug × voice, which would otherwise let
    # if_sara succeed instead of falling through).
    test_slug = "fallthrough_only_im_nicola"
    Phrase.create!(tenant: @tenant, slug: test_slug, label: "X",
                   kind: "user", text_it: "x", text_en: "x",
                   render_status: "rendered", last_rendered_at: Time.current)
    @tenant.update!(
      greeting_variant: test_slug,
      voice_rotation_enabled: true,
      voice_rotation_voices: "if_sara,im_nicola",
      voice_rotation_index: 0
    )
    # Only im_nicola exists for this slug; if_sara doesn't.
    setup_pre_rendered_greeting(test_slug, voice: "im_nicola")

    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: "{}")

    seed_call(flow_state: "answered")
    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339995555")
    post_event answered_payload

    # First rotation pick was if_sara (no file for test_slug) → fell
    # through → tenant.greeting_voice = im_nicola.
    assert_match %r{/im_nicola/}, captured["audio_url"]
  ensure
    cleanup_greeting_files
  end

  # === Cloned voice (Chatterbox) takes priority over Kokoro when ready ===

  test "tenant with voice_clone_ready=true plays cloned audio path (_t<id>)" do
    @tenant.update_columns(
      voice_sample_path: "tenant_#{@tenant.id}.wav",
      voice_clone_consent_at: Time.current,
      voice_clone_active: true,
      voice_clone_rendered_at: Time.current
    )
    cloned_dir = @tenant.cloned_voice_dir
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: cloned_dir)
    seed_call(flow_state: "answered")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: '{"data":{"result":"ok"}}')

    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339991111")
    post_event answered_payload

    assert_match %r{/#{cloned_dir}/}, captured["audio_url"]
    refute_match %r{/im_nicola/}, captured["audio_url"], "should NOT use the global Kokoro voice"
  ensure
    cleanup_greeting_files
  end

  test "tenant with voice_clone_active but no rendered file falls back to Kokoro" do
    @tenant.update_columns(
      voice_sample_path: "tenant_#{@tenant.id}.wav",
      voice_clone_consent_at: Time.current,
      voice_clone_active: true,
      voice_clone_rendered_at: Time.current
    )
    # NOTE: no setup_pre_rendered_greeting for cloned voice → file missing.
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "im_nicola")
    seed_call(flow_state: "answered")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: "{}")

    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339991111")
    post_event answered_payload

    # No cloned WAV exists → fell back to Kokoro im_nicola.
    assert_match %r{/im_nicola/}, captured["audio_url"]
  ensure
    cleanup_greeting_files
  end

  test "tenant with voice_clone_active=false skips cloned path entirely" do
    @tenant.update_columns(
      voice_sample_path: "tenant_#{@tenant.id}.wav",
      voice_clone_consent_at: Time.current,
      voice_clone_active: false,
      voice_clone_rendered_at: Time.current
    )
    cloned_dir = @tenant.cloned_voice_dir
    # Even though the cloned file IS present, voice_clone_active=false → ignored.
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: cloned_dir)
    setup_pre_rendered_greeting(@tenant.greeting_variant, voice: "im_nicola")
    seed_call(flow_state: "answered")
    captured = nil
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .with { |req| captured = JSON.parse(req.body); true }
      .to_return(status: 200, body: "{}")

    @tenant.calls.find_by!(call_control_id: CCID).update!(from_number: "+393339991111")
    post_event answered_payload

    assert_match %r{/im_nicola/}, captured["audio_url"]
    refute_match %r{/#{cloned_dir}/}, captured["audio_url"]
  ensure
    cleanup_greeting_files
  end

  # === call.hangup ===

  test "call.hangup marks flow_state done and stamps contact.last_called_at" do
    seed_call(flow_state: "answered", contact: contacts(:regular))
    post_event event_envelope("call.hangup")
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "done", call.flow_state
  end

  test "call.hangup after call.answered captures billable_seconds and telnyx_cost_usd" do
    seed_call(flow_state: "answered", contact: contacts(:regular))
    # Pretend Telnyx answered the call 12 seconds ago.
    Call.find_by!(call_control_id: CCID).update!(answered_at: 12.seconds.ago)

    post_event event_envelope("call.hangup")

    call = Call.find_by!(call_control_id: CCID)
    assert call.hung_up_at.present?, "hung_up_at must be stamped on hangup"
    assert call.billable_seconds && call.billable_seconds >= 11
    expected = Pricing.telnyx_voice_usd(call.billable_seconds)
    assert_in_delta expected, call.telnyx_cost_usd.to_f, 1e-9
  end

  test "call.hangup with no answered_at bills $0 (rejected before answer)" do
    seed_call(flow_state: "done", contact: contacts(:regular))
    post_event event_envelope("call.hangup")
    call = Call.find_by!(call_control_id: CCID)
    assert call.hung_up_at.present?
    assert_nil call.billable_seconds
    assert_equal 0.0, call.telnyx_cost_usd.to_f
  end

  test "call.hangup during screening pre-recording (no recording) finalizes :unknown and notifies" do
    seed_call(flow_state: "screening_prompt_playing", contact: contacts(:regular)) # status :screening, recording_url nil
    assert_enqueued_jobs 1, only: NotifyJob do
      post_event event_envelope("call.hangup")
    end
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "unknown", call.status, "abandoned-at-screening must leave the :screening limbo"
    assert_equal "done", call.flow_state
  end

  test "call.hangup during screening_recording does NOT finalize (a recording may still arrive)" do
    seed_call(flow_state: "screening_recording", contact: contacts(:regular))
    assert_no_enqueued_jobs only: NotifyJob do
      post_event event_envelope("call.hangup")
    end
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "screening", call.status, "left for the recording.saved race / watchdog, not finalized here"
    assert_equal "done", call.flow_state
  end

  test "a recording that arrives after the caller hung up is still classified" do
    seed_call(flow_state: "screening_recording", contact: contacts(:regular))
    post_event event_envelope("call.hangup")

    assert_enqueued_with(job: ScreeningJob) do
      assert_enqueued_with(job: PersistRecordingJob) do
        post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/late.wav")
      end
    end
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "https://api.telnyx.com/v2/recordings/late.wav", call.recording_url
    assert_equal "screening", call.status
  end

  test "a caller who hangs up on the greeting is reported as abandoned, not recorded" do
    seed_call(flow_state: "screening_prompt_playing", contact: contacts(:regular))
    record_stub = stub_action(CCID, :record_start)

    assert_no_enqueued_jobs only: ScreeningJob do
      assert_enqueued_jobs 1, only: NotifyJob do
        post_event event_envelope("call.playback.ended", { "call_control_id" => CCID, "status" => "call_hangup" })
        post_event event_envelope("call.hangup")
        post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/whole.mp3", format: "mp3")
      end
    end
    assert_not_requested record_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "unknown", call.status
    assert_nil call.recording_url
  end

  test "Telnyx's own recording of the whole call never replaces the caller's message" do
    seed_call(flow_state: "screening_recording", contact: contacts(:regular))
    post_event event_envelope("call.hangup")

    assert_enqueued_jobs 1, only: ScreeningJob do
      post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/whole.mp3", format: "mp3")
      post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/ours.wav", format: "wav")
    end
    assert_equal "https://api.telnyx.com/v2/recordings/ours.wav", Call.find_by!(call_control_id: CCID).recording_url
  end

  test "a duplicate late recording delivery does not classify the call twice" do
    seed_call(flow_state: "screening_recording", contact: contacts(:regular))
    post_event event_envelope("call.hangup")

    assert_enqueued_jobs 1, only: ScreeningJob do
      post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/late.wav")
      post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/late.wav")
    end
  end

  test "a voicemail recording that arrives after the hangup is still transcribed" do
    seed_call(flow_state: "recording", status: :recording, contact: contacts(:regular))
    post_event event_envelope("call.hangup")

    assert_enqueued_with(job: TranscribeRecordingJob) do
      post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/late-vm.wav")
    end
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "completed", call.status
    assert_equal "https://api.telnyx.com/v2/recordings/late-vm.wav", call.recording_url
  end

  test "the outgoing leg of a transfer is not treated as a new inbound call" do
    payload = initiated_payload
    payload["data"]["payload"]["direction"] = "outgoing"

    assert_no_difference -> { Call.count } do
      post_event payload
    end
    assert_response :success
    assert_not_requested :post, %r{api\.telnyx\.com/v2/calls/.*/actions/answer}
  end

  test "a bridged transfer starts the billing clock" do
    seed_call(flow_state: "transfer_dialing", status: :legit, contact: contacts(:regular))

    post_event event_envelope("call.bridged")

    call = Call.find_by!(call_control_id: CCID)
    assert_equal "bridged", call.flow_state
    assert_not_nil call.answered_at
  end

  test "call.initiated persists the railsdav lookup snapshot and refreshes the contact name" do
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Dr Rossi", policy: "screen", addressbook: "Pazienti",
              contact_id: 42, spam_global: false }.to_json
    )
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    call = Call.find_by!(call_control_id: CCID)
    assert_equal "screen", call.external_policy
    assert_equal "Pazienti", call.external_addressbook
    assert_equal 42, call.external_contact_id
    refute call.spam_global?
    assert_equal "Dr Rossi", call.contact.name, "stale/blank local name re-synced from railsdav"
    assert_requested answer_stub
  ensure
    ENV["RAILSDAV_API_URL"] = ""
    ENV["RAILSDAV_API_TOKEN"] = ""
  end

  test "an auto-captured railsdav match is screened without adopting its unverified name" do
    with_railsdav_env do
      stub_request(:get, "http://railsdav.test:3000/api/contact_lookup")
        .with(query: { phone: CALLER_FROM, username: "default" })
        .to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { match: true, name: "Sedicente Mario", policy: "screen", addressbook: "default",
                  contact_id: 9, groups: [ "Unknown callers" ], via: "own", origin: "caller" }.to_json
        )
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_nil call.contact.name, "the caller's own claim must not become the local contact name"
      assert_equal "caller", call.external_origin
      assert_equal "Sedicente Mario", call.external_name
    end
  end

  test "an auto-captured railsdav match does not overwrite an existing local contact name" do
    @tenant.contacts.create!(phone: CALLER_FROM, name: "Idraulico")
    with_railsdav_env do
      stub_request(:get, "http://railsdav.test:3000/api/contact_lookup")
        .with(query: { phone: CALLER_FROM, username: "default" })
        .to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { match: true, name: "Sedicente Mario", policy: "screen", addressbook: "default",
                  contact_id: 9, via: "own", origin: "caller" }.to_json
        )
      stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_equal "Idraulico", Call.find_by!(call_control_id: CCID).contact.name
    end
  end

  test "a family-book railsdav match names the contact but is still screened" do
    with_railsdav_env do
      stub_request(:get, "http://railsdav.test:3000/api/contact_lookup")
        .with(query: { phone: CALLER_FROM, username: "default" })
        .to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { match: true, name: "Zia Pina", policy: "screen", addressbook: nil, contact_id: nil,
                  groups: [], via: "family", origin: nil, family_member: "anna" }.to_json
        )
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "screening", call.status
      assert_equal "Zia Pina", call.contact.name
      assert_equal "family", call.external_via
      assert_equal "anna", call.external_family_member
      assert_equal "Zia Pina", call.external_name
      assert_nil call.external_origin
    end
  end

  test "recording.saved for a voicemail reports the completed call to railsdav" do
    with_railsdav_env do
      seed_call(flow_state: "recording")
      stub_action(CCID, :hangup)

      assert_enqueued_jobs 1, only: RailsdavCallEventJob do
        post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/vm.wav")
      end
      assert_equal "completed", Call.find_by!(call_control_id: CCID).status
    end
  end

  test "call.answered stamps answered_at" do
    seed_call(flow_state: "answered", contact: contacts(:regular))
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/playback_start")
      .to_return(status: 200, body: "{}")
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/speak")
      .to_return(status: 200, body: "{}")

    post_event answered_payload

    call = Call.find_by!(call_control_id: CCID)
    assert call.answered_at.present?, "answered_at must be stamped on call.answered"
  end

  # === unknown events ===

  test "unknown event_type is acknowledged with 200" do
    post_event event_envelope("call.cost")
    assert_response :success
  end

  test "call.gather.ended (DTMF, currently unused) is acknowledged but does nothing" do
    seed_call(flow_state: "screening_recording")
    post_event event_envelope("call.gather.ended", { "call_control_id" => CCID, "digits" => "1" })
    assert_response :success
    # No state change — the controller has no use for the event in this flow.
    assert_equal "screening_recording", Call.find_by!(call_control_id: CCID).flow_state
  end

  # === Malformed / partial payloads degrade gracefully (TEST-5) ===

  test "valid JSON without a data envelope is acknowledged (200) and creates nothing" do
    assert_no_difference -> { Call.count } do
      post_event({ "foo" => "bar" })
    end
    assert_response :success
  end

  test "call.initiated with missing from/to does not create a Call and still 200s" do
    assert_no_difference -> { Call.count } do
      post_event event_envelope("call.initiated", { "call_control_id" => "v3:malformed-init" })
    end
    assert_response :success
    assert_nil Call.find_by(call_control_id: "v3:malformed-init")
  end

  test "recording.saved for an unknown call is a no-op 200" do
    post_event event_envelope("call.recording.saved", { "call_control_id" => "v3:unknown-rec" })
    assert_response :success
  end

  test "unparseable body reaching the controller is acknowledged (200), not a 500" do
    # Content-Type text/plain so Rails' own JSON middleware doesn't 400 it
    # first; this exercises the controller's request_payload JSON.parse rescue.
    post telnyx_voice_url(token: @token), params: "<<not json>>",
         headers: { "Content-Type" => "text/plain" }
    assert_response :success
  end

  # === P0-1 / REL-2: a failing goodbye must never block classification ===

  test "recording.saved still enqueues ScreeningJob when the cosmetic goodbye raises" do
    seed_call(flow_state: "screening_recording")
    # With no goodbye playing, nothing would ever end the call: it is hung up
    # at once rather than left in silence until the stuck-call sweep.
    hangup_stub = stub_action(CCID, :hangup)
    # Force play_goodbye to blow up (stands in for a SQLite busy error in
    # pick_voice_for_call! under contention) by making its first call raise.
    # The classification enqueue is the load-bearing work and must survive; we
    # must still ACK 200. (minitest/mock isn't bundled here, so swap the
    # singleton method directly.)
    original = LanguageResolver.method(:for)
    LanguageResolver.define_singleton_method(:for) { |_call| raise "boom" }
    begin
      assert_enqueued_jobs 1, only: ScreeningJob do
        post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/abc.wav")
      end
      assert_response :success
    ensure
      LanguageResolver.define_singleton_method(:for, original)
    end
    call = Call.find_by!(call_control_id: CCID)
    assert_requested hangup_stub
    assert_equal "done", call.flow_state
    assert_equal "https://api.telnyx.com/v2/recordings/abc.wav", call.recording_url
  end

  test "a goodbye Telnyx refuses to play ends the call instead of leaving it open" do
    seed_call(flow_state: "screening_recording")
    stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/speak")
      .to_return(status: 422, body: '{"errors":[{"detail":"call is not active"}]}')
    hangup_stub = stub_action(CCID, :hangup)

    post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/abc.wav")

    assert_requested hangup_stub
    assert_equal "done", Call.find_by!(call_control_id: CCID).flow_state
  end

  test "the recording length comes from Telnyx's start and end times" do
    seed_call(flow_state: "screening_recording")
    stub_action(CCID, :speak)

    post_event event_envelope("call.recording.saved", {
      "call_control_id" => CCID,
      "recording_urls" => { "wav" => "https://api.telnyx.com/v2/recordings/len.wav" },
      "recording_started_at" => "2026-12-22T10:00:00.000000Z",
      "recording_ended_at" => "2026-12-22T10:00:12.400000Z"
    })

    assert_equal 12, Call.find_by!(call_control_id: CCID).duration_seconds
  end

  # === P0-2 / REL-1: a failed transfer must fall back to voicemail ===

  test "failed transfer falls back to voicemail instead of stranding the caller in transfer_dialing" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    # Telnyx rejects the transfer command (e.g. invalid destination → 422).
    failed_transfer = stub_request(:post, "https://api.telnyx.com/v2/calls/#{CCID}/actions/transfer")
                        .to_return(status: 422, body: '{"errors":[{"detail":"bad"}]}',
                                   headers: { "Content-Type" => "application/json" })
    # No recording yet: nothing can be played or recorded on an unanswered call.
    answer_stub = stub_action(CCID, :answer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested failed_transfer
    assert_requested answer_stub
    call = Call.find_by!(call_control_id: CCID)
    assert_equal "voicemail_answering", call.flow_state, "must not be left stranded in transfer_dialing"
    assert_equal "recording", call.status
    assert_equal({ "disposition" => "voicemail", "basis" => "whitelist" }, call.routing, "the phone never rang")
    assert_not_requested @push_stub
  end

  # === Ring, no answer, voicemail ===

  test "an allowed caller rings the operator's phone and the push goes out while it rings" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    transfer = nil
    stub_request(:post, action_url(CCID, :transfer))
      .with { |req| transfer = JSON.parse(req.body); true }
      .to_return(status: 200, body: "{}")

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    call = Call.find_by!(call_control_id: CCID)
    assert_equal RING_TO, transfer["to"]
    assert_equal 15, transfer["timeout_secs"]
    assert_equal "ring:#{call.id}", Base64.strict_decode64(transfer["target_leg_client_state"])
    assert_equal "transfer_dialing", call.flow_state
    assert_equal({ "disposition" => "ring", "basis" => "whitelist", "ring" => "ringing" }, call.routing)
    assert_equal 408, call.redirect_cause
    assert_requested @push_stub, times: 1
    assert_nil call.notified_at, "the push about a later voicemail must still go out"
  end

  test "nobody answers: the caller hears the prompt, then the beep, and leaves a message" do
    call = seed_ringing_call
    answer_stub = stub_action(CCID, :answer)
    prompt_stub = stub_prompt
    record = nil
    record_stub = stub_request(:post, action_url(CCID, :record_start))
                    .with { |req| record = JSON.parse(req.body); true }
                    .to_return(status: 200, body: "{}")
    hangup_stub = stub_action(CCID, :hangup)

    post_event dialled_leg_event("call.hangup", call)
    assert_requested answer_stub
    assert_not_requested prompt_stub
    assert_equal %w[voicemail_answering recording no_answer], [ call.reload.flow_state, call.status, call.ring_result ]

    post_event answered_payload
    assert_requested prompt_stub
    assert_not_requested record_stub
    assert_equal "voicemail_prompt_playing", call.reload.flow_state

    post_event event_envelope("call.speak.ended")
    assert_equal "recording", call.reload.flow_state
    assert_equal [ true, 120, 6 ], record.values_at("play_beep", "max_length", "timeout_secs")

    assert_enqueued_jobs 1, only: TranscribeRecordingJob do
      post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/vm.wav")
    end
    assert_requested hangup_stub
    assert_equal "completed", call.reload.status
  end

  test "each voicemail step runs once when Telnyx delivers its events twice" do
    call = seed_ringing_call
    answer_stub = stub_action(CCID, :answer)
    prompt_stub = stub_prompt
    record_stub = stub_action(CCID, :record_start)

    2.times { post_event dialled_leg_event("call.hangup", call) }
    2.times { post_event answered_payload }
    2.times { post_event event_envelope("call.playback.ended") }
    post_event dialled_leg_event("call.hangup", call)

    [ answer_stub, prompt_stub, record_stub ].each { |stub| assert_requested stub, times: 1 }
    assert_equal "recording", call.reload.flow_state
  end

  test "a ringing phone that diverts back to us is refused and the caller reaches voicemail" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    stub_action(CCID, :transfer)
    answer_stub = stub_action(CCID, :answer)
    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    original = Call.find_by!(call_control_id: CCID)

    diverted = history_info_for(RING_TO)
    returning = {
      "showing the number that was called" => initiated_payload(ccid: "v3:loop-1", from: TENANT_TO),
      "showing our Telnyx number"          => initiated_payload(ccid: "v3:loop-2", from: Setting.get("telnyx_phone_number")),
      "showing the original caller"        => initiated_payload(ccid: "v3:loop-3", history_info: diverted),
      "showing nobody"                     => initiated_payload(ccid: "v3:loop-4", from: "anonymous", history_info: diverted)
    }
    returning.each do |how, payload|
      ccid = payload.dig("data", "payload", "call_control_id")
      reject_stub = stub_request(:post, action_url(ccid, :reject)).with(body: hash_including("cause" => "USER_BUSY"))
      assert_no_difference -> { [ Call.count, Contact.count ].sum }, how do
        assert_no_enqueued_jobs(only: NotifyJob) { post_event payload }
      end
      assert_requested reject_stub
    end
    assert_requested @push_stub, times: 1 # the one for the original call

    post_event dialled_leg_event("call.hangup", original)
    assert_requested answer_stub
    assert_equal "voicemail_answering", original.reload.flow_state
  end

  test "a call from our own number is refused also after the ring is over" do
    seed_call(flow_state: "voicemail_answering", status: :recording)
    reject_stub = stub_action("v3:loop-late", :reject)

    assert_no_difference -> { Call.count } do
      2.times { post_event initiated_payload(ccid: "v3:loop-late", from: TENANT_TO, history_info: history_info_for(RING_TO)) }
    end
    assert_requested reject_stub, times: 2
  end

  test "somebody calling from another owner's dedicated number is a caller like any other" do
    tenants(:other).update!(dedicated_number: "+390299999999")
    answer_stub = stub_action(CCID, :answer)
    post_event initiated_payload(from: "+390299999999", history_info: history_info_for(@tenant.mobile_number))
    assert_requested answer_stub
    assert_equal "screening", Call.find_by!(call_control_id: CCID).status
  end

  test "a returning call is recognised when it resolves to another tenant than the one it rings for" do
    other = tenants(:other)
    other.update!(forward_back_number: RING_TO)
    other.calls.create!(call_sid: "v3:other-ringing", call_control_id: "v3:other-ringing", status: :legit,
                        flow_state: "transfer_dialing", from_number: CALLER_FROM, to_number: TENANT_TO)
    reject_stub = stub_action(CCID, :reject)

    # RING_TO is nobody's mobile number, so this one falls to the default tenant.
    assert_no_difference -> { Call.count } do
      post_event initiated_payload(history_info: history_info_for(RING_TO))
    end
    assert_requested reject_stub
  end

  test "a second person diverted from the phone while it rings is treated as a normal caller" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: "+393335550001", whitelisted: true)
    seed_ringing_call
    busy = history_info_for(RING_TO, cause: 486)

    { "+393335550000" => "answered", "+393335550001" => "voicemail_answering" }.each do |from, flow_state|
      ccid = "v3:second-#{from.last(4)}"
      answer_stub = stub_action(ccid, :answer)

      post_event initiated_payload(ccid: ccid, from: from, history_info: busy)

      assert_requested answer_stub
      assert_equal flow_state, Call.find_by!(call_control_id: ccid).flow_state
    end
  end

  test "a phone that just diverted the call to us is not rung again" do
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    { 408 => "already_rang", 302 => "diverts_everything" }.each do |cause, skip|
      ccid = "v3:diverted-#{cause}"
      answer_stub = stub_action(ccid, :answer)

      post_event initiated_payload(ccid: ccid, history_info: history_info_for(@tenant.mobile_number, cause: cause))

      assert_requested answer_stub
      call = Call.find_by!(call_control_id: ccid)
      assert_equal "voicemail_answering", call.flow_state
      assert_equal({ "disposition" => "voicemail", "basis" => "whitelist", "ring_skip" => skip }, call.routing)
      assert_equal cause, call.redirect_cause
    end
    assert_not_requested @push_stub
  end

  test "a contact set to voicemail goes straight to a message" do
    @tenant.update!(forward_back_number: RING_TO)
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "voicemail", name: "Zio", addressbook: "Family",
                    policy_source: "group", policy_group: "Parenti", contact_url: "https://contacts.example.com/contacts/1")
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      call = Call.find_by!(call_control_id: CCID)
      assert_equal "voicemail_answering", call.flow_state
      assert_equal({ "disposition" => "voicemail", "basis" => "group", "group" => "Parenti" }, call.routing)
      assert_equal "https://contacts.example.com/contacts/1", call.external_contact_url
      assert_not_requested @push_stub
    end
  end

  test "the end of a conversation is not mistaken for an unanswered ring" do
    call = seed_ringing_call
    post_event event_envelope("call.bridged")
    post_event dialled_leg_event("call.hangup", call)

    # No answer stub: answering the caller again would raise in WebMock.
    assert_response :success
    assert_equal %w[bridged legit answered], [ call.reload.flow_state, call.status, call.ring_result ]
  end

  test "a bridge reported only for the dialled leg counts as answered" do
    call = seed_ringing_call
    post_event dialled_leg_event("call.bridged", call)
    assert_equal %w[bridged answered], [ call.reload.flow_state, call.ring_result ]
    assert_not_nil call.answered_at
  end

  test "a transfer that connects although its command looked refused counts as answered" do
    call = seed_call(flow_state: "voicemail_answering", status: :recording,
                     routing: { "disposition" => "voicemail", "basis" => "whitelist" })
    post_event dialled_leg_event("call.bridged", call)
    assert_equal %w[bridged legit], [ call.reload.flow_state, call.status ]
    assert_equal({ "disposition" => "ring", "basis" => "whitelist", "ring" => "answered" }, call.routing)
  end

  test "a transfer that connects after the beep turns the message into a conversation" do
    call = seed_call(flow_state: "recording", status: :recording,
                     routing: { "disposition" => "voicemail", "basis" => "whitelist" })
    stop_stub = stub_action(CCID, :record_stop)

    post_event dialled_leg_event("call.bridged", call)
    post_event event_envelope("call.bridged")
    # No hangup stub: cutting the conversation would raise in WebMock.
    assert_no_enqueued_jobs only: TranscribeRecordingJob do
      post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/half.wav")
    end

    assert_requested stop_stub, times: 1
    assert_equal %w[bridged legit answered], [ call.reload.flow_state, call.status, call.ring_result ]
    assert_nil call.recording_url
  end

  test "a conversation whose bridge events were lost is neither missed nor cut by the sweep" do
    call = seed_ringing_call
    post_event dialled_leg_event("call.answered", call)
    post_event answered_payload
    assert_equal %w[bridged answered], [ call.reload.flow_state, call.ring_result ]
    assert_not_nil call.answered_at

    call.update_columns(updated_at: 11.minutes.ago)
    SweepStuckCallsJob.new.perform # no hangup stub

    post_event dialled_leg_event("call.hangup", call)
    post_event event_envelope("call.hangup")
    assert_not_requested :post, action_url(CCID, :answer)
    assert_equal %w[done legit answered], [ call.reload.flow_state, call.status, call.ring_result ]
  end

  test "a call marked as spam while it rings stays spam, answered or not" do
    { "call.bridged" => "bridged", "call.hangup" => "done" }.each do |event, flow_state|
      call = seed_ringing_call
      call.update!(status: :spam)
      assert_no_enqueued_jobs(only: NotifyJob) { post_event event_envelope(event) }
      assert_equal [ flow_state, "spam" ], [ call.reload.flow_state, call.status ]
      call.destroy!
    end
  end

  test "a call marked as spam leads to no message: not when the ring ends, not when one was being left" do
    hangup = stub_action(CCID, :hangup)
    call = seed_ringing_call
    call.update!(status: :spam)
    post_event dialled_leg_event("call.hangup", call)
    assert_equal %w[done spam], [ call.reload.flow_state, call.status ]
    assert_requested hangup, times: 1

    call.update!(flow_state: "recording")
    post_event recording_saved_payload(url: "https://api.telnyx.com/v2/recordings/x.wav")
    assert_equal %w[done spam], [ call.reload.flow_state, call.status ]
  end

  test "a caller who hangs up while the phone rings is not answered afterwards" do
    call = seed_ringing_call
    assert_no_enqueued_jobs only: NotifyJob do
      post_event event_envelope("call.hangup")
      post_event dialled_leg_event("call.hangup", call)
    end
    assert_not_requested :post, action_url(CCID, :answer)
    assert_equal %w[done unknown no_answer], [ call.reload.flow_state, call.status, call.ring_result ]
  end

  test "when the push for the ringing call failed, the missed call is pushed" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    stub_action(CCID, :transfer)
    stub_request(:post, %r{\Ahttp://ntfy\.test/}).to_return(status: 503)

    assert_no_enqueued_jobs only: NotifyJob do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_enqueued_jobs 1, only: NotifyJob do
      2.times { post_event event_envelope("call.hangup") }
    end
  end

  test "a caller gone before the push for the ringing call has failed is pushed as missed too" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    stub_action(CCID, :transfer)
    stub_request(:post, %r{\Ahttp://ntfy\.test/}).to_return do
      Call.where(call_control_id: CCID).update_all(flow_state: "done", status: Call.statuses[:unknown])
      { status: 503 }
    end

    assert_enqueued_jobs 1, only: NotifyJob do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_equal "done", Call.find_by!(call_control_id: CCID).flow_state
  end

  test "a caller gone before Telnyx refused to ring the phone is pushed as missed" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    stub_request(:post, action_url(CCID, :transfer)).to_return do
      call = Call.find_by!(call_control_id: CCID)
      call.update_columns(flow_state: "done", status: "unknown", routing: call.routing_with_ring("no_answer"))
      { status: 422 }
    end

    assert_enqueued_jobs 1, only: NotifyJob do
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_equal "voicemail", Call.find_by!(call_control_id: CCID).routing_disposition
  end

  test "a caller who hangs up before the beep is reported once as a missed call" do
    %w[voicemail_answering voicemail_prompt_playing].each do |state|
      call = seed_call(flow_state: state, status: :recording)
      assert_enqueued_jobs 1, only: NotifyJob do
        post_event event_envelope("call.playback.ended", { "call_control_id" => CCID, "status" => "call_hangup" })
        2.times { post_event event_envelope("call.hangup") }
      end
      assert_not_requested :post, action_url(CCID, :record_start)
      assert_equal %w[done unknown], [ call.reload.flow_state, call.status ], state
      call.destroy!
    end
  end

  test "a prompt that cannot be played still leads to the recording" do
    call = seed_call(flow_state: "voicemail_answering", status: :recording)
    stub_request(:post, %r{/actions/(speak|playback_start)\z}).to_return(status: 422, body: "{}")
    record_stub = stub_action(CCID, :record_start)

    post_event answered_payload

    assert_requested record_stub
    assert_equal "recording", call.reload.flow_state
  end

  test "an error while preparing the prompt still leads to the recording" do
    call = seed_call(flow_state: "voicemail_answering", status: :recording)
    record_stub = stub_action(CCID, :record_start)
    original = VoiceSelector.method(:for_call!)
    VoiceSelector.define_singleton_method(:for_call!) { |_call| raise ActiveRecord::StatementTimeout, "database is locked" }
    begin
      post_event answered_payload
    ensure
      VoiceSelector.define_singleton_method(:for_call!, original)
    end

    assert_requested record_stub
    assert_equal "recording", call.reload.flow_state
  end

  test "a recording that fails ends the call and is reported as a missed call" do
    { "recording" => :recording, "screening_recording" => :screening }.each do |flow_state, status|
      call = seed_call(flow_state: flow_state, status: status)
      WebMock.reset_executed_requests!
      hangup_stub = stub_action(CCID, :hangup)

      assert_enqueued_jobs 1, only: NotifyJob do
        2.times { post_event event_envelope("call.recording.error", { "call_control_id" => CCID, "reason" => "Internal server error" }) }
        post_event event_envelope("call.hangup")
      end

      assert_requested hangup_stub, times: 1
      assert_equal %w[done unknown], [ call.reload.flow_state, call.status ]
      call.destroy!
    end
  end

  test "a refused recording ends the call instead of leaving the caller in silence" do
    call = seed_call(flow_state: "voicemail_prompt_playing", status: :recording)
    stub_request(:post, action_url(CCID, :record_start)).to_return(status: 422, body: "{}")
    hangup_stub = stub_action(CCID, :hangup)

    post_event event_envelope("call.playback.ended")

    assert_requested hangup_stub
    assert_equal "done", call.reload.flow_state
  end

  # === Call modes ===

  test "quiet mode sends a contact allowed by the address book default to voicemail" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.update_columns(call_mode: "quiet", call_mode_until: nil)
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "allow", name: "Collega", addressbook: "Work",
                    policy_source: "addressbook")
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested answer_stub
      assert_equal({ "disposition" => "voicemail", "basis" => "addressbook", "mode" => "quiet" },
                   Call.find_by!(call_control_id: CCID).routing)
    end
  end

  test "open mode rings for a caller nobody knows" do
    @tenant.update!(forward_back_number: RING_TO)
    @tenant.update_columns(call_mode: "open", call_mode_until: nil)
    transfer_stub = stub_action(CCID, :transfer)

    post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

    assert_requested transfer_stub
    assert_equal({ "disposition" => "ring", "basis" => "mode", "mode" => "open", "ring" => "ringing" },
                 Call.find_by!(call_control_id: CCID).routing)
  end

  # === Local copy of the address book's decision ===

  test "the local lists follow the address book for a saved contact" do
    @tenant.update!(forward_back_number: RING_TO)
    contact = @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    { "block" => [ false, true ], "allow" => [ true, false ], "screen" => [ false, false ] }.each do |policy, lists|
      ccid = "v3:copy-#{policy}"
      %i[answer reject transfer].each { |action| stub_action(ccid, action) }
      with_railsdav_env do
        stub_railsdav(CALLER_FROM, username: "default", policy: policy, name: "Anna", addressbook: "Family",
                      policy_source: "contact")
        post_event initiated_payload(ccid: ccid, history_info: history_info_for(@tenant.mobile_number))
      end
      assert_equal lists, [ contact.reload.whitelisted, contact.blacklisted ], policy
    end
  end

  test "somebody let through only by the address book's default is a stranger again once deleted from it" do
    @tenant.update!(forward_back_number: RING_TO)
    stub_action(CCID, :transfer)
    reject_stub = stub_action("v3:deleted", :reject)
    with_railsdav_env do
      stub_railsdav(CALLER_FROM, username: "default", policy: "allow", name: "Anna", addressbook: "Family",
                    policy_source: "addressbook")
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
      assert_equal "transfer_dialing", Call.find_by!(call_control_id: CCID).flow_state

      stub_railsdav_unknown(CALLER_FROM, spam_global: true)
      post_event initiated_payload(ccid: "v3:deleted", history_info: history_info_for(@tenant.mobile_number))
    end
    assert_requested reject_stub
  end

  test "a block railsdav has not taken yet is not undone by the next call" do
    reject_stub = stub_action(CCID, :reject)
    with_railsdav_env do
      stub_request(:post, "http://railsdav.test:3000/api/contacts/set_policy").to_return(status: 503)
      result = ContactPolicySetter.call(tenant: @tenant, phone: CALLER_FROM, policy: "block", source: "console")
      assert result.pending?
      stub_railsdav(CALLER_FROM, username: "default", policy: "screen", name: "Anna", addressbook: "Family")

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested reject_stub
      assert result.contact.reload.blacklisted
    end
  end

  test "a choice railsdav has not taken yet replaces its outdated one, on calls and in the console" do
    @tenant.update!(call_mode: "open")
    with_railsdav_env do
      stub_request(:post, "http://railsdav.test:3000/api/contacts/set_policy").to_return(status: 503)
      stub_railsdav(CALLER_FROM, username: "default", policy: "allow", policy_source: "contact", name: "Anna",
                                 addressbook: "Family", spam_global: true)
      { "voicemail" => "voicemail_answering", "screen" => "answered" }.each do |choice, flow_state|
        ContactPolicySetter.call(tenant: @tenant, phone: CALLER_FROM, policy: choice, source: "console")
        stub_action("v3:#{choice}", :answer)
        post_event initiated_payload(ccid: "v3:#{choice}", history_info: history_info_for(@tenant.mobile_number))

        assert_equal flow_state, Call.find_by!(call_control_id: "v3:#{choice}").flow_state
        assert_equal choice, CurrentCallPolicy.for(tenant: @tenant, phone: CALLER_FROM).policy
      end
    end
  end

  test "a tenant not linked to railsdav is not served from the default user's address book" do
    other = tenants(:other)
    other.update_columns(railsdav_username: nil)
    with_railsdav_env do
      stub_lookup(CALLER_FROM, nil, { match: true, name: "Mamma", policy: "allow", contact_id: 1 })
      answer_stub = stub_action(CCID, :answer)

      post_event initiated_payload(history_info: history_info_for(other.mobile_number))

      assert_requested answer_stub
      call = other.calls.find_by!(call_control_id: CCID)
      assert_equal "screening", call.status
      assert_nil call.contact.name
      assert_not call.contact.whitelisted
      assert_nil call.external_lookup_meta
    end
  end

  test "a tenant not linked to railsdav is still protected by the global spam list" do
    other = tenants(:other)
    other.update_columns(railsdav_username: nil)
    with_railsdav_env do
      stub_lookup(CALLER_FROM, nil, { match: true, name: "Mamma", policy: "allow", contact_id: 1,
                                      spam_global: true, spam_metadata: SPAM_METADATA })
      reject_stub = stub_action(CCID, :reject)

      post_event initiated_payload(history_info: history_info_for(other.mobile_number))

      assert_requested reject_stub
      call = other.calls.find_by!(call_control_id: CCID)
      assert_equal "spam_db_global", call.ai_classification_source
      assert_nil call.external_name
    end
  end

  test "the default tenant uses the default user's address book without a username" do
    @tenant.update_columns(railsdav_username: nil, forward_back_number: RING_TO)
    with_railsdav_env do
      stub_lookup(CALLER_FROM, nil, { match: true, name: "Mamma", policy: "allow", contact_id: 1 })
      transfer_stub = stub_action(CCID, :transfer)

      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))

      assert_requested transfer_stub
      assert_equal "Mamma", Call.find_by!(call_control_id: CCID).contact.name
    end
  end

  test "an unanswered lookup leaves the local lists alone" do
    @tenant.update!(forward_back_number: RING_TO)
    contact = @tenant.contacts.create!(phone: CALLER_FROM, whitelisted: true)
    transfer_stub = stub_action(CCID, :transfer)
    with_railsdav_env do
      stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_timeout
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    end
    assert_requested transfer_stub
    assert contact.reload.whitelisted
  end

  # === P2-5: STIR/SHAKEN attestation capture ===

  test "call.initiated captures STIR/SHAKEN attestation when present" do
    answer_stub = stub_action(CCID, :answer)
    payload = initiated_payload(history_info: history_info_for(@tenant.mobile_number))
    payload["data"]["payload"]["stir_shaken"] = { "attestation_level" => "A" }
    post telnyx_voice_url(token: @token), params: payload.to_json,
         headers: { "Content-Type" => "application/json" }
    assert_requested answer_stub
    assert_equal "A", Call.find_by!(call_control_id: CCID).attestation
  end

  # === P1-7: the dispatcher always 200s, even when a handler raises ===

  test "a raising handler still returns 200 so Telnyx never replays a webhook storm" do
    # Make a collaborator deep in handle_initiated blow up; the top-level rescue
    # must still ACK 200 (a 5xx would make Telnyx re-deliver and replay the flow).
    original = RailsdavContactsClient.method(:lookup)
    RailsdavContactsClient.define_singleton_method(:lookup) { |*| raise "boom" }
    begin
      post_event initiated_payload(history_info: history_info_for(@tenant.mobile_number))
      assert_response :success
    ensure
      RailsdavContactsClient.define_singleton_method(:lookup, original)
    end
  end

  # === P1-4: call.bridged confirms a transfer connected ===

  test "call.bridged moves a connected transfer from transfer_dialing to bridged" do
    seed_call(flow_state: "transfer_dialing", status: :legit)
    post_event event_envelope("call.bridged", { "call_control_id" => CCID, "state" => "bridged" })
    assert_response :success
    assert_equal "bridged", Call.find_by!(call_control_id: CCID).flow_state
  end

  test "playback.ended with a non-completed status still advances the flow (logged, not stranded)" do
    seed_call(flow_state: "hanging_up_after_speak")
    hangup_stub = stub_action(CCID, :hangup)
    post_event event_envelope("call.playback.ended", { "call_control_id" => CCID, "status" => "failed" })
    assert_requested hangup_stub
    assert_equal "done", Call.find_by!(call_control_id: CCID).flow_state
  end

  private

  def seed_call(flow_state:, contact: nil, screening_transcript: nil, status: :screening,
                answered_at: nil, troll_segment_index: 0, routing: nil)
    @tenant.calls.create!(
      routing: routing,
      call_sid: CCID, call_control_id: CCID,
      from_number: CALLER_FROM, to_number: TENANT_TO,
      flow_state: flow_state, status: status,
      contact: contact || @tenant.contacts.find_or_create_by!(phone: CALLER_FROM),
      screening_transcript: screening_transcript,
      answered_at: answered_at,
      troll_segment_index: troll_segment_index
    )
  end

  def seed_ringing_call
    seed_call(flow_state: "transfer_dialing", status: :legit,
              routing: { "disposition" => "ring", "basis" => "whitelist", "ring" => "ringing" })
  end

  # An event of the leg the transfer dialled: its own id, our client state.
  def dialled_leg_event(event_type, call)
    event_envelope(event_type, {
      "call_control_id" => "v3:dialled-leg-1",
      "client_state"    => Base64.strict_encode64("ring:#{call.id}"),
      "direction"       => "outgoing",
      "from"            => TENANT_TO,
      "to"              => RING_TO
    })
  end

  def post_event(payload)
    post telnyx_voice_url(token: @token), params: payload.to_json,
         headers: { "Content-Type" => "application/json" }
  end

  def initiated_payload(to: TENANT_TO, history_info: nil, ccid: CCID, from: CALLER_FROM)
    payload = {
      "call_control_id" => ccid,
      "call_leg_id"     => "leg-1",
      "call_session_id" => "sess-1",
      "from"            => from,
      "to"              => to,
      "direction"       => "incoming",
      "state"           => "parked",
      "calling_party_type" => "pstn"
    }
    payload["sip_headers"] = [ history_info ] if history_info
    event_envelope("call.initiated", payload)
  end

  def answered_payload
    event_envelope("call.answered", { "call_control_id" => CCID, "from" => CALLER_FROM, "to" => TENANT_TO })
  end

  def recording_saved_payload(url:, format: "wav")
    event_envelope("call.recording.saved", {
      "call_control_id" => CCID,
      "format"          => format,
      "recording_urls"  => { format => url },
      "duration_seconds" => 15
    })
  end

  def event_envelope(event_type, payload = { "call_control_id" => CCID })
    {
      "data" => {
        "event_type" => event_type,
        "id" => "evt-#{event_type}-1",
        "occurred_at" => Time.now.utc.iso8601,
        "payload" => payload,
        "record_type" => "event"
      }
    }
  end

  def history_info_for(mobile, cause: 408)
    {
      "name"  => "History-Info",
      "value" => "<sip:#{mobile}@telecomitalia.it;user=phone>;index=1, " \
                 "<sip:#{TENANT_TO}@telecomitalia.it;user=phone;cause=#{cause}>;index=1.1"
    }
  end

  def action_url(ccid, action)
    "https://api.telnyx.com/v2/calls/#{ccid}/actions/#{action}"
  end

  # Played as a file or spoken, depending on what is rendered on this machine.
  def stub_prompt
    stub_request(:post, %r{/actions/(speak|playback_start)\z}).to_return(status: 200, body: "{}")
  end

  def stub_action(ccid, action)
    stub_request(:post, action_url(ccid, action))
      .to_return(status: 200, body: '{"data":{"result":"ok"}}',
                 headers: { "Content-Type" => "application/json" })
  end

  def with_railsdav_env
    prev_url   = ENV["RAILSDAV_API_URL"]
    prev_token = ENV["RAILSDAV_API_TOKEN"]
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "test-railsdav-token"
    yield
  ensure
    ENV["RAILSDAV_API_URL"]   = prev_url
    ENV["RAILSDAV_API_TOKEN"] = prev_token
  end

  SPAM_METADATA = { source: "ntfy_report", report_count: 3, first_reported_at: "2026-04-01T12:00:00Z" }.freeze

  def stub_railsdav(phone, username:, policy:, name:, addressbook:, spam_global: false, **extra)
    body = { match: true, name: name, policy: policy, addressbook: addressbook, contact_id: 1, **extra }
    body.merge!(spam_global: true, spam_metadata: SPAM_METADATA) if spam_global
    stub_lookup(phone, username, body)
  end

  # In no address book.
  def stub_railsdav_unknown(phone, spam_global:)
    stub_lookup(phone, "default", { match: false, spam_global: spam_global, spam_metadata: SPAM_METADATA })
  end

  def stub_lookup(phone, username, body)
    stub_request(:get, "http://railsdav.test:3000/api/contact_lookup")
      .with(query: { phone: phone, username: username }.compact)
      .to_return(
        status: 200,
        body: body.to_json,
        headers: { "Content-Type" => "application/json" }
      )
  end

  def setup_pre_rendered_greeting(slug, voice: nil)
    @greeting_paths ||= []
    voice ||= @tenant.greeting_voice
    tone  = @tenant.greeting_tone
    path  = GreetingsStorage.path_for(slug, voice, tone)
    FileUtils.mkdir_p(path.dirname)
    File.binwrite(path, "RIFF dummy")
    @greeting_paths << path
  end

  def cleanup_greeting_files
    Array(@greeting_paths).each { |p| FileUtils.rm_f(p) }
  end
end
