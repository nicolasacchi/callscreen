require "test_helper"

class RailsdavPolicyJobTest < ActiveJob::TestCase
  URL = "http://railsdav.test:3000/api/contacts/set_policy"

  setup do
    @tenant = tenants(:default)
    @contact = contacts(:regular)
    @prev = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
    ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
  end

  teardown { ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = @prev }

  test "sends the decision with the contact's number, name and railsdav user" do
    sent = nil
    stub_request(:post, URL).with { |req| sent = JSON.parse(req.body) }.to_return(status: 200, body: "{}")
    RailsdavPolicyJob.perform_now(decision("voicemail").id, "Mario Rossi")
    assert_equal({ "phone" => @contact.phone, "policy" => "voicemail", "name" => "Mario Rossi", "username" => "default" },
                 sent.except("decided_at"))
  end

  test "a late retry does not undo a newer choice made in the address book" do
    book = "allow"
    changed_at = 1.minute.ago
    stub_request(:post, URL).to_return do |request|
      sent = JSON.parse(request.body)
      superseded = Time.iso8601(sent["decided_at"]) < changed_at
      book = sent["policy"] unless superseded
      { status: 200, body: { ok: true, superseded: superseded }.to_json }
    end
    late = decision("block")
    late.update_columns(created_at: 10.minutes.ago)

    assert_no_enqueued_jobs(only: RailsdavPolicyJob) { RailsdavPolicyJob.perform_now(late.id) }
    assert_requested :post, URL, times: 1
    assert_equal "allow", book
  end

  test "an older decision never overwrites a newer one" do
    stub_request(:post, URL).to_return(status: 200, body: "{}")
    older = decision("block")
    decision("allow")
    RailsdavPolicyJob.perform_now(older.id)
    assert_not_requested :post, URL
  end

  test "a decision about another contact does not hold this one back" do
    stub_request(:post, URL).to_return(status: 200, body: "{}")
    mine = decision("block")
    decision("allow", contact: contacts(:vip))
    RailsdavPolicyJob.perform_now(mine.id)
    assert_requested :post, URL, times: 1
  end

  test "an outage is retried, a refusal is not" do
    stub_request(:post, URL).to_return(status: 503)
    assert_enqueued_jobs(1, only: RailsdavPolicyJob) { RailsdavPolicyJob.perform_now(decision("block").id) }

    stub_request(:post, URL).to_return(status: 422)
    assert_no_enqueued_jobs(only: RailsdavPolicyJob) { RailsdavPolicyJob.perform_now(decision("block").id) }
  end

  test "a decision is outstanding until railsdav has taken or refused it" do
    { 200 => false, 422 => false, 503 => true }.each do |status, outstanding|
      stub_request(:post, URL).to_return(status: status, body: "{}")
      pending = decision("block")
      assert_nil RailsdavPolicyJob.outstanding_choice(@contact), "delivered at once"

      RailsdavPolicyJob.deliver_later(pending, nil)
      assert_equal "block", RailsdavPolicyJob.outstanding_choice(@contact)
      assert_nil RailsdavPolicyJob.outstanding_choice(contacts(:vip))

      RailsdavPolicyJob.perform_now(pending.id)
      assert_equal outstanding, RailsdavPolicyJob.outstanding_choice(@contact).present?, status.to_s
    end
  end

  test "a newer delivered decision ends the wait for an older one, and so does time" do
    RailsdavPolicyJob.deliver_later(decision("block"), nil)
    travel(7.hours) { assert_nil RailsdavPolicyJob.outstanding_choice(@contact) }
    assert_equal "block", RailsdavPolicyJob.outstanding_choice(@contact)

    decision("allow")
    assert_nil RailsdavPolicyJob.outstanding_choice(@contact)
  end

  test "a contact deleted in the meantime ends the job quietly" do
    id = decision("block").id
    @contact.destroy!
    assert_no_enqueued_jobs(only: RailsdavPolicyJob) { RailsdavPolicyJob.perform_now(id) }
    assert_not_requested :post, URL
  end

  private

  def decision(policy, contact: @contact)
    AuditLog.record(action: ContactPolicySetter::AUDIT_ACTION, subject: contact, tenant: @tenant, policy: policy)
  end
end
