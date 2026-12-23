require "test_helper"
require "rake"

class PublishLocalChoicesTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  LOOKUP = "http://railsdav.test:3000/api/contact_lookup"
  SET_POLICY = "http://railsdav.test:3000/api/contacts/set_policy"

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("callscreen:publish_local_choices")
    @prev = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
    ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
    @blocked = contacts(:spammer)
    @trusted = contacts(:vip)
    @sent = []
    stub_request(:post, SET_POLICY).with { |request| @sent << JSON.parse(request.body) }.to_return(status: 200, body: "{}")
    stub_lookup({ match: false, spam_global: false })
    # The task runs on the main object.
    test = self
    TOPLEVEL_BINDING.receiver.define_singleton_method(:sleep) { |_| test.instance_variable_get(:@on_sleep)&.call }
  end

  teardown do
    TOPLEVEL_BINDING.receiver.singleton_class.remove_method(:sleep)
    ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = @prev
  end

  test "a dry run lists what would be sent and writes nothing" do
    know @blocked, policy: "screen", policy_source: "addressbook"
    out = nil
    assert_no_difference(-> { AuditLog.count }) { out = run_task }
    assert_includes out, "Contact #{@blocked.id} #{@blocked.phone}: block (address book: screen, from the addressbook)"
    assert_includes out, "1 to send"
    assert_empty @sent
  end

  test "APPLY=1 sends the choices of contacts for whom the address book has none of their own" do
    know @blocked, policy: "screen", policy_source: "addressbook"
    know @trusted, policy: "voicemail", policy_source: "group", policy_group: "Work"
    assert_includes run_task(apply: "1"), "2 sent"
    assert_equal [ [ @blocked.phone, "block" ], [ @trusted.phone, "allow" ] ].sort,
                 @sent.map { |body| body.values_at("phone", "policy") }.sort
    assert @blocked.reload.blacklisted
    assert @trusted.reload.whitelisted
    assert_equal [ "upgrade" ], AuditLog.where(action: "set_call_policy").map { |log| log.metadata["source"] }.uniq
  end

  test "a choice made in the address book and numbers it does not hold are left alone" do
    know @blocked, policy: "allow", policy_source: "contact"
    know @trusted, policy: "screen", via: "family"
    @blocked.tenant.contacts.create!(phone: "anonymous", blacklisted: true)
    assert_includes run_task(apply: "1"), "0 sent"
    assert_empty @sent
  end

  test "an address book that stops answering halfway leaves everything unchanged" do
    know @blocked, policy: "screen", policy_source: "addressbook"
    know @trusted, policy: "screen", policy_source: "addressbook"
    last = [ @blocked, @trusted ].max_by(&:id)
    stub_request(:get, LOOKUP).with(query: hash_including("phone" => last.phone)).to_timeout

    error = nil
    assert_no_difference -> { AuditLog.count } do
      _out, error = capture_io { assert_raises(SystemExit) { invoke(apply: "1") } }
    end
    assert_match(/did not answer.*Nothing was changed/, error)
    assert_empty @sent
  end

  test "more contacts than the address book answers in a minute" do
    Contact.update_all(whitelisted: false, blacklisted: false)
    70.times { |i| tenants(:default).contacts.create!(phone: "+3933312345#{i.to_s.rjust(2, "0")}", blacklisted: true) }
    answered = 0
    stub_request(:get, LOOKUP).with(query: hash_including({})).to_return do
      next { status: 429 } if (answered += 1) > 60
      { status: 200, headers: { "Content-Type" => "application/json" },
        body: { match: true, via: "own", policy: "screen", policy_source: "addressbook", contact_id: 1 }.to_json }
    end
    @on_sleep = -> { answered = 0 }
    assert_includes run_task(apply: "1"), "70 sent"
  end

  test "a choice railsdav does not take at once is reported and retried" do
    know @blocked, policy: "screen", policy_source: "addressbook"
    stub_request(:post, SET_POLICY).to_return(status: 503)
    assert_enqueued_jobs 1, only: RailsdavPolicyJob do
      assert_includes run_task(apply: "1"), "will be retried"
    end
  end

  test "contacts of a tenant railsdav does not serve are never looked up" do
    tenants(:other).update_columns(railsdav_username: nil)
    contacts(:other_unknown).update_columns(blacklisted: true)
    run_task(apply: "1")
    assert_not_requested :get, LOOKUP, query: hash_including("phone" => contacts(:other_unknown).phone)
  end

  private

  def know(contact, **answer)
    stub_lookup({ match: true, name: "Mario Rossi", addressbook: "Contacts", contact_id: 7, via: "own", origin: nil }.merge(answer),
                phone: contact.phone)
  end

  def stub_lookup(body, phone: nil)
    stub_request(:get, LOOKUP).with(query: hash_including({ "phone" => phone }.compact))
      .to_return(status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" })
  end

  def run_task(apply: nil)
    capture_io { invoke(apply: apply) }.first
  end

  def invoke(apply:)
    ENV["APPLY"] = apply
    task = Rake::Task["callscreen:publish_local_choices"]
    task.reenable
    task.invoke
  ensure
    ENV.delete("APPLY")
  end
end
