require "test_helper"

class NtfyActionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @tenant = tenants(:default)
    @call = @tenant.calls.create!(
      call_sid: "ntfy-action-1", call_control_id: "ntfy-action-1",
      from_number: "+393334445555", status: :spam
    )
  end

  test "policy allow: trusts the caller and records who decided" do
    tap_policy("allow")

    assert_response :ok
    contact = @tenant.contacts.find_by!(phone: @call.from_number)
    assert contact.whitelisted?
    refute contact.blacklisted?
    log = AuditLog.find_by!(action: "whitelist_number", subject_type: "Call", subject_id: @call.id)
    assert_nil log.actor_id
    assert_equal "ntfy", log.metadata["source"]
  end

  test "policy block: blocks the caller and marks the call as spam" do
    @call.update!(status: :uncertain)

    tap_policy("block")

    assert_response :ok
    assert @tenant.contacts.find_by!(phone: @call.from_number).blacklisted?
    assert_equal "spam", @call.reload.status
    assert AuditLog.exists?(action: "block_number", subject_type: "Call", subject_id: @call.id)
  end

  test "policy screen: a trusted caller is questioned again, the call keeps its status" do
    contact = @tenant.contacts.create!(phone: @call.from_number, whitelisted: true)
    @call.update!(status: :completed, contact: contact)

    tap_policy("screen")

    assert_response :ok
    refute contact.reload.whitelisted?
    assert_equal "completed", @call.reload.status
  end

  test "policy refuses a withheld caller, since that would trust every withheld caller" do
    shared = @tenant.contacts.create!(phone: "anonymous")
    @call.update!(from_number: "anonymous", contact: shared)

    assert_no_difference -> { AuditLog.count } do
      tap_policy("allow")
    end

    assert_response :unprocessable_content
    refute shared.reload.whitelisted?
  end

  test "policy: a choice the address book could not take yet is a success" do
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "test-token"
    stub_request(:post, "http://railsdav.test:3000/api/contacts/set_policy").to_return(status: 503)

    tap_policy("allow")

    assert_response :ok
    assert @tenant.contacts.find_by!(phone: @call.from_number).whitelisted?
  ensure
    ENV["RAILSDAV_API_URL"]   = ""
    ENV["RAILSDAV_API_TOKEN"] = ""
  end

  test "the token of one choice is refused for any other choice" do
    tok = NtfyActionToken.encode(call_id: @call.id, action: "policy_screen")

    %w[allow voicemail block inherit].each do |policy|
      post ntfy_policy_call_url(@call.id, policy, t: tok)
      assert_response :unauthorized, policy
    end
    post ntfy_not_spam_call_url(@call.id, t: tok)
    assert_response :unauthorized
    refute @tenant.contacts.exists?(phone: @call.from_number)
  end

  test "not_spam marks the call legit and tells the classifier" do
    post ntfy_not_spam_call_url(@call.id, t: NtfyActionToken.encode(call_id: @call.id, action: "not_spam"))

    assert_response :ok
    assert_equal "legit", @call.reload.status
    log = AuditLog.recent.first
    assert_equal "mark_legit", log.action
    assert_equal "ntfy", log.metadata["source"]
  end

  test "not_spam sends a blocked number back to the assistant: the next call is answered" do
    contact = @tenant.contacts.create!(phone: @call.from_number, blacklisted: true)
    @call.update!(contact: contact)
    answer = stub_command("answer")

    tap_not_spam
    assert_response :ok
    refute contact.reload.blacklisted?

    telnyx_event("call.initiated", "call_control_id" => "v3:after-not-spam", "from" => @call.from_number,
                                   "to" => "+390999000001", "direction" => "incoming")
    assert_equal "screening", Call.find_by!(call_control_id: "v3:after-not-spam").status
    assert_requested answer
  end

  test "not_spam takes back an automatic block the local copy has already lost" do
    contact = @tenant.contacts.create!(phone: @call.from_number)
    @call.update!(contact: contact)
    ContactPolicySetter.call(tenant: @tenant, phone: contact.phone, policy: "block", source: "auto_blacklist")
    contact.reload.update!(blacklisted: false)

    tap_not_spam

    assert_response :ok
    decision = AuditLog.where(action: ContactPolicySetter::AUDIT_ACTION, subject_id: contact.id).order(:id).last
    assert_equal "screen", decision.metadata["policy"]
  end

  test "not_spam leaves the choice for a number that is not blocked alone" do
    contact = @tenant.contacts.create!(phone: @call.from_number, whitelisted: true)
    @call.update!(contact: contact)

    tap_not_spam

    assert_response :ok
    assert contact.reload.whitelisted?
    refute AuditLog.exists?(action: ContactPolicySetter::AUDIT_ACTION, subject_id: contact.id)
  end

  test "a number on the shared spam list gets through once let through" do
    with_railsdav do
      stub_request(:post, "http://railsdav.test:3000/api/contacts/set_policy").to_return(status: 200, body: "{}")
      stub_request(:get, "http://railsdav.test:3000/api/contact_lookup").with(query: hash_including({}))
        .to_return(status: 200, body: { match: false, spam_global: true, spam_metadata: { report_count: 1 } }.to_json,
                   headers: { "Content-Type" => "application/json" })
      stub_command("(transfer|answer)")
      stub_request(:post, ENV["NTFY_URL"]).to_return(status: 200)
      @call.update!(ai_classification_source: "spam_db_global")

      tap_policy("allow")
      telnyx_event("call.initiated", "call_control_id" => "v3:after-allow", "from" => @call.from_number,
                                     "to" => "+390999000001", "direction" => "incoming")

      refute_equal "spam", Call.find_by!(call_control_id: "v3:after-allow").status
    end
  end

  test "policy block ends a call that is ringing or leaving a message, for good" do
    %w[transfer_dialing voicemail_answering voicemail_prompt_playing recording].each do |state|
      ccid = "v3:live-#{state}"
      live = @tenant.calls.create!(call_sid: ccid, call_control_id: ccid, from_number: @call.from_number,
                                   status: state == "transfer_dialing" ? :legit : :recording, flow_state: state,
                                   routing: { "disposition" => "ring", "basis" => "mode", "ring" => "ringing" })
      hangup = stub_request(:post, "https://api.telnyx.com/v2/calls/#{ccid}/actions/hangup").to_return(status: 200, body: "{}")

      post ntfy_policy_call_url(live.id, "block", t: NtfyActionToken.encode(call_id: live.id, action: "policy_block"))
      assert_response :ok
      assert_requested hangup, times: 1

      # What Telnyx may still send: the phone stops ringing, a late pickup, the cut recording.
      telnyx_event("call.hangup", "call_control_id" => "v3:leg", "client_state" => Base64.strict_encode64("ring:#{live.id}"))
      telnyx_event("call.bridged", "call_control_id" => ccid)
      telnyx_event("call.recording.saved", "call_control_id" => ccid, "recording_url" => "https://api.telnyx.com/v2/recordings/x.wav")
      assert_equal [ "spam", "done", nil ], live.reload.values_at(:status, :flow_state, :recording_url), state
    end
  end

  test "policy block does not cut off a conversation or a finished call" do
    %w[bridged done].each do |state|
      @call.update!(flow_state: state, status: :legit)
      tap_policy("block")
      assert_response :ok
      assert_equal [ "spam", state ], @call.reload.values_at(:status, :flow_state)
    end
    assert_not_requested :post, %r{api\.telnyx\.com/v2/calls/.+/actions/hangup}
  end

  test "not_spam mid-troll hangs up the active call leg" do
    @call.update!(flow_state: "troll_playing")
    hangup = stub_request(:post, %r{api\.telnyx\.com/v2/calls/.+/actions/hangup}).to_return(status: 200, body: "{}")

    post ntfy_not_spam_call_url(@call.id, t: NtfyActionToken.encode(call_id: @call.id, action: "not_spam"))

    assert_response :ok
    assert_requested hangup
    assert_equal "done", @call.reload.flow_state
  end

  test "mark_spam: valid token flips status + creates audit row" do
    @call.update!(status: :legit)
    tok = NtfyActionToken.encode(call_id: @call.id, action: "mark_spam")
    post ntfy_spam_call_url(@call.id, t: tok)
    assert_response :ok
    assert_equal "spam", @call.reload.status
    assert_equal "ntfy", AuditLog.recent.first.metadata["source"]
  end

  test "handled settles the call, and a second tap is a success too" do
    leave_message
    2.times do
      post ntfy_handled_call_url(@call.id, t: NtfyActionToken.encode(call_id: @call.id, action: "handled"))
      assert_response :ok
    end
    refute @call.reload.to_follow_up?
    assert_equal "ntfy", AuditLog.where(action: "handle_call", subject_id: @call.id).first.metadata["source"]
  end

  test "mark_spam settles the caller's messages even when the call was already stored as spam" do
    message = @tenant.calls.create!(call_sid: "ntfy-message", from_number: @call.from_number, status: :completed,
                                    recording_url: "https://example.com/1.wav")
    @call.update!(ai_classification_source: "rate_limit")
    post ntfy_spam_call_url(@call.id, t: NtfyActionToken.encode(call_id: @call.id, action: "mark_spam"))
    assert_response :ok
    refute message.to_follow_up?
  end

  test "handled refuses a wrong, foreign or expired token" do
    leave_message
    foreign = tenants(:other).calls.create!(call_sid: "ntfy-foreign", from_number: @call.from_number, status: :completed)
    expired = NtfyActionToken.encode(call_id: @call.id, action: "handled")
    [ nil, "garbage", NtfyActionToken.encode(call_id: @call.id, action: "mark_spam"),
      NtfyActionToken.encode(call_id: foreign.id, action: "handled") ].each do |token|
      post ntfy_handled_call_url(@call.id, t: token)
      assert_response :unauthorized, token.inspect
    end
    travel(NtfyActionToken::EXPIRES_IN + 1.minute) do
      post ntfy_handled_call_url(@call.id, t: expired)
      assert_response :unauthorized
    end
    assert_nil @call.reload.handled_at
  end

  test "rejects token issued for a different action" do
    tok = NtfyActionToken.encode(call_id: @call.id, action: "policy_allow")
    post ntfy_spam_call_url(@call.id, t: tok)
    assert_response :unauthorized
  end

  test "rejects token bound to a different call_id" do
    other = @tenant.calls.create!(
      call_sid: "ntfy-other-1", call_control_id: "ntfy-other-1",
      from_number: "+393331111111", status: :spam
    )
    tok = NtfyActionToken.encode(call_id: other.id, action: "policy_allow")
    post ntfy_policy_call_url(@call.id, "allow", t: tok)  # tok is for `other`, URL says @call
    assert_response :unauthorized
  end

  test "rejects missing or tampered token" do
    post ntfy_spam_call_url(@call.id, t: "garbage")
    assert_response :unauthorized

    post ntfy_spam_call_url(@call.id)
    assert_response :unauthorized
  end

  test "404 when the token's call no longer exists" do
    tok = NtfyActionToken.encode(call_id: 999_999, action: "policy_allow")
    post ntfy_policy_call_url(999_999, "allow", t: tok)
    assert_response :not_found
  end

  test "report_spam_globally: success posts to railsdav, audits, marks call spam" do
    @call.update!(status: :legit)
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "test-token"
    stub_request(:post, "http://railsdav.test:3000/api/spam_reports").to_return(status: 200, body: "{}")

    tok = NtfyActionToken.encode(call_id: @call.id, action: "report_spam_globally")
    post ntfy_report_spam_globally_call_url(@call.id, t: tok)
    assert_response :ok
    assert_equal "spam", @call.reload.status
    log = AuditLog.recent.first
    assert_equal "report_spam_globally", log.action
    assert_equal true, log.metadata["railsdav_ack"]
    assert_equal "ntfy", log.metadata["source"]
  ensure
    ENV.delete("RAILSDAV_API_URL")
    ENV.delete("RAILSDAV_API_TOKEN")
  end

  test "report_spam_globally: railsdav failure surfaces 502 to ntfy" do
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "test-token"
    stub_request(:post, "http://railsdav.test:3000/api/spam_reports").to_return(status: 503, body: "boom")

    tok = NtfyActionToken.encode(call_id: @call.id, action: "report_spam_globally")
    post ntfy_report_spam_globally_call_url(@call.id, t: tok)
    assert_response :bad_gateway
    log = AuditLog.recent.first
    assert_equal "report_spam_globally", log.action
    assert_equal false, log.metadata["railsdav_ack"]
  ensure
    ENV.delete("RAILSDAV_API_URL")
    ENV.delete("RAILSDAV_API_TOKEN")
  end

  test "policy allow mid-troll hangs up the active call leg" do
    @call.update!(flow_state: "troll_playing", status: :spam)
    stub_request(:post, %r{api\.telnyx\.com/v2/calls/.+/actions/hangup}).to_return(status: 200, body: "{}")

    tap_policy("allow")
    assert_response :ok
    assert_equal "done", @call.reload.flow_state
    assert_requested :post, %r{api\.telnyx\.com/v2/calls/#{@call.call_control_id}/actions/hangup}
  end

  test "policy allow while not in a spam-playback state does NOT issue a hangup" do
    @call.update!(flow_state: "done", status: :spam)
    tap_policy("allow")
    assert_response :ok
    assert_not_requested :post, %r{api\.telnyx\.com/v2/calls/.+/actions/hangup}
  end

  private

  def leave_message
    @call.update!(status: :completed, recording_url: "https://example.com/1.wav")
  end

  def tap_not_spam
    post ntfy_not_spam_call_url(@call.id, t: NtfyActionToken.encode(call_id: @call.id, action: "not_spam"))
  end

  def stub_command(verb)
    stub_request(:post, %r{api\.telnyx\.com/v2/calls/.+/actions/#{verb}}).to_return(status: 200, body: "{}")
  end

  def telnyx_event(type, payload)
    post telnyx_voice_url(token: ENV.fetch("WEBHOOK_TOKEN")),
         params: { data: { event_type: type, payload: payload } }.to_json, headers: { "Content-Type" => "application/json" }
    assert_response :ok
  end

  def with_railsdav
    previous = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "test-token"
    yield
  ensure
    ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = previous
  end

  def tap_policy(policy)
    post ntfy_policy_call_url(@call.id, policy, t: NtfyActionToken.encode(call_id: @call.id, action: "policy_#{policy}"))
  end
end
