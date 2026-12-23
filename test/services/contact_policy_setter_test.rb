require "test_helper"

class ContactPolicySetterTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  URL = "http://railsdav.test:3000/api/contacts/set_policy"
  PHONE = "+393331234567"

  setup do
    @tenant = tenants(:default)
    @prev = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
    ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
  end

  teardown { ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = @prev }

  test "every choice sets the local copy, is audited and reaches railsdav" do
    { "allow" => [ true, false ], "screen" => [ false, false ], "voicemail" => [ false, false ],
      "block" => [ false, true ], "inherit" => [ false, false ] }.each do |policy, flags|
      sent = nil
      stub_request(:post, URL)
        .with(headers: { "Authorization" => "Bearer tok" }) { |req| sent = JSON.parse(req.body) }
        .to_return(status: 200, body: { ok: true }.to_json)
      # Both flags must follow the new choice, whatever was set before.
      @tenant.contacts.find_or_create_by!(phone: PHONE).update_columns(whitelisted: policy != "allow", blacklisted: policy == "allow")

      result = set(policy, actor: @tenant)

      assert result.ok?, policy
      refute result.pending?, policy
      assert_equal flags, [ result.contact.whitelisted, result.contact.blacklisted ], policy
      log = AuditLog.order(:id).last
      assert_equal({ "phone" => PHONE, "policy" => policy, "username" => "default",
                     "decided_at" => log.created_at.iso8601(6) }, sent)
      assert_equal [ "set_call_policy", result.contact, @tenant ],
                   [ log.action, Contact.find(log.subject_id), log.actor ]
      assert_equal [ policy, "console" ], log.metadata.values_at("policy", "source")
    end
  end

  test "a number typed without its country code is stored and sent as E.164" do
    stub_request(:post, URL).to_return(status: 200, body: "{}")
    result = ContactPolicySetter.call(tenant: @tenant, phone: "333 1234567", policy: "allow", source: "console", name: "Mario")
    assert_equal PHONE, result.contact.phone
    assert_requested(:post, URL) { |req| JSON.parse(req.body).values_at("phone", "name") == [ PHONE, "Mario" ] }
  end

  test "a withheld or invalid number is refused and touches nothing" do
    assert_no_difference [ "Contact.count", "AuditLog.count" ] do
      [ "anonymous", "", nil, "+1" ].each do |phone|
        result = ContactPolicySetter.call(tenant: @tenant, phone: phone, policy: "block", source: "console")
        refute result.ok?
        assert_equal "unlistable", result.error
      end
    end
    assert_not_requested :post, URL
  end

  test "an old choice about withheld callers can be taken back, and only that" do
    contact = @tenant.contacts.create!(phone: "anonymous", blacklisted: true)
    %w[allow voicemail block inherit].each do |policy|
      refute ContactPolicySetter.call(tenant: @tenant, phone: "anonymous", policy: policy, source: "console").ok?, policy
    end
    assert contact.reload.blacklisted

    result = ContactPolicySetter.call(tenant: @tenant, phone: "anonymous", policy: "screen", source: "console")
    assert result.ok?
    refute result.pending?
    refute contact.reload.blacklisted
    assert_equal contact.id, AuditLog.find_by!(action: "set_call_policy").subject_id
    refute ContactPolicySetter.call(tenant: @tenant, phone: "anonymous", policy: "screen", source: "console").ok?
    assert_not_requested :post, URL
  end

  test "a choice that does not exist is refused" do
    assert_no_difference [ "Contact.count", "AuditLog.count" ] do
      assert_equal "invalid_policy", set("whatever").error
      assert_equal "invalid_policy", set(nil).error
    end
  end

  test "with railsdav down the local copy counts at once and the job takes over" do
    stub_request(:post, URL).to_timeout
    result = nil
    assert_enqueued_jobs(1, only: RailsdavPolicyJob) { result = set("block") }
    assert result.ok?
    assert result.pending?
    assert result.contact.reload.blacklisted

    WebMock.reset!
    sent = stub_request(:post, URL).with(body: hash_including("phone" => PHONE, "policy" => "block"))
                                   .to_return(status: 200, body: "{}")
    perform_enqueued_jobs(only: RailsdavPolicyJob)
    assert_requested sent, times: 1
  end

  test "without railsdav the choice stays local and nothing is pending" do
    ENV["RAILSDAV_API_URL"] = ""
    result = nil
    assert_no_enqueued_jobs(only: RailsdavPolicyJob) { result = set("allow") }
    assert result.ok?
    refute result.pending?
    assert result.contact.whitelisted
  end

  test "a tenant with no railsdav user never writes into the default user's address book" do
    tenants(:other).update_columns(railsdav_username: nil)
    result = ContactPolicySetter.call(tenant: tenants(:other), phone: PHONE, policy: "allow", source: "console")
    assert result.ok?
    refute result.pending?
    assert_equal tenants(:other), result.contact.tenant
    assert_not_requested :post, URL
  end

  private

  def set(policy, actor: nil)
    ContactPolicySetter.call(tenant: @tenant, phone: PHONE, policy: policy, source: "console", actor: actor)
  end
end
