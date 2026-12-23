require "test_helper"

class CallTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test "total_cost_usd sums telnyx + moonshot when both set" do
    call = Call.new(telnyx_cost_usd: 0.0014, moonshot_cost_usd: 0.0002)
    assert_in_delta 0.0016, call.total_cost_usd, 1e-9
  end

  test "total_cost_usd treats nil as 0" do
    assert_equal 0.0, Call.new.total_cost_usd
    assert_equal 0.5, Call.new(telnyx_cost_usd: 0.5).total_cost_usd
    assert_equal 0.5, Call.new(moonshot_cost_usd: 0.5).total_cost_usd
  end

  test "llm_classified? is true only for ai_classification_source=llm" do
    assert_not Call.new.llm_classified?
    assert_not Call.new(ai_classification_source: "rate_limit").llm_classified?
    assert_not Call.new(ai_classification_source: "keyword").llm_classified?
    assert     Call.new(ai_classification_source: "llm").llm_classified?
  end

  test "spam_evidence_note prefers ai_summary, appends confidence, collapses control chars" do
    call = Call.new(ai_classification: { "summary" => "Telemarketing\r\nenergia", "confidence" => 0.92 })
    assert_equal "Telemarketing energia (conf 92%)", call.spam_evidence_note
  end

  test "spam_evidence_note falls back to reason and is nil without LLM evidence" do
    assert_equal "Robocall", Call.new(ai_classification: { "reason" => "Robocall" }).spam_evidence_note
    assert_nil Call.new.spam_evidence_note
  end

  test "external lookup accessors read the persisted railsdav snapshot" do
    call = Call.new(spam_global: true, external_lookup_meta: {
      "policy" => "screen", "addressbook" => "Pazienti", "contact_id" => 42,
      "spam_metadata" => { "report_count" => 8, "source" => "ntfy_report" }
    })
    assert call.spam_global?
    assert_equal "screen", call.external_policy
    assert_equal "Pazienti", call.external_addressbook
    assert_equal 42, call.external_contact_id
    assert_equal 8, call.spam_global_meta["report_count"]
  end

  test "identity accessors read the railsdav snapshot and the classifier's declared identity" do
    call = Call.new(
      external_lookup_meta: { "via" => "family", "origin" => "family", "family_member" => "anna", "name" => "Zia Pina" },
      ai_classification: { "caller_name" => "Mario Rossi", "caller_org" => "Idraulica Rossi" }
    )
    assert_equal "family", call.external_via
    assert_equal "family", call.external_origin
    assert_equal "anna", call.external_family_member
    assert_equal "Zia Pina", call.external_name
    assert_equal "Mario Rossi", call.declared_caller_name
    assert_equal "Idraulica Rossi", call.declared_caller_org
  end

  test "identity accessors are nil without a snapshot or a classification" do
    call = Call.new
    assert_nil call.external_via
    assert_nil call.external_origin
    assert_nil call.external_family_member
    assert_nil call.external_name
    assert_nil call.declared_caller_name
    assert_nil call.declared_caller_org
  end

  test "routing and policy accessors read what was stored, and are nil on an older call" do
    call = screening_call
    call.update!(
      routing: { "disposition" => "voicemail", "basis" => "group", "group" => "Famiglia", "ring_skip" => "already_rang" },
      external_lookup_meta: { "policy" => "allow", "policy_source" => "group", "policy_group" => "Famiglia",
                              "contact_url" => "https://contacts.example.com/contacts/1" }
    )
    call = Call.find(call.id)
    assert_equal %w[voicemail group already_rang], [ call.routing_disposition, call.routing_basis, call.ring_skip ]
    assert_nil call.ring_result
    assert_equal "group", call.external_policy_source
    assert_equal "Famiglia", call.external_policy_group
    assert_equal "https://contacts.example.com/contacts/1", call.external_contact_url

    old = Call.new
    assert_nil old.routing_disposition
    assert_nil old.routing_basis
    assert_nil old.ring_skip
    assert_nil old.ring_result
    assert_nil old.external_contact_url
  end

  test "saved_contact? is true only for a match in the operator's own book that somebody saved" do
    saved = ->(meta) { Call.new(external_lookup_meta: meta).saved_contact? }
    assert saved.call({ "contact_id" => 1, "via" => "own" })
    assert saved.call({ "contact_id" => 1 }), "an address book that does not send `via` matches its own book"
    assert_not saved.call({ "contact_id" => 1, "via" => "own", "origin" => "caller" })
    assert_not saved.call({ "via" => "family", "name" => "Zia Pina" })
    assert_not saved.call({ "spam_metadata" => { "report_count" => 3 } })
    assert_not saved.call(nil)
  end

  test "spoken_language_name is in the owner's language, and nil for their own or an unknown one" do
    owner = tenants(:default)
    name = ->(language) { Call.new(tenant: owner, detected_language: language).spoken_language_name }

    owner.admin_locale = "it"
    assert_equal [ "francese", "inglese", nil, nil ], [ "fr", "en", "it", nil ].map(&name)
    owner.admin_locale = "en"
    assert_equal [ "French", nil, "Italian" ], [ "fr", "en", "it" ].map(&name)
  end

  test "a blank declared name or organisation reads as nil" do
    call = Call.new(ai_classification: { "caller_name" => "", "caller_org" => nil })
    assert_nil call.declared_caller_name
    assert_nil call.declared_caller_org
  end

  test "a status change to legit is reported to railsdav when it is configured" do
    with_railsdav_url("http://railsdav.test:3000") do
      call = screening_call
      assert_enqueued_jobs 1, only: RailsdavCallEventJob do
        call.update!(status: :legit)
      end
    end
  end

  test "an update that leaves the status alone reports nothing" do
    with_railsdav_url("http://railsdav.test:3000") do
      call = screening_call
      call.update!(status: :legit)
      assert_no_enqueued_jobs only: RailsdavCallEventJob do
        call.update!(flow_state: "done")
      end
    end
  end

  test "a status change is not reported when railsdav is not configured" do
    with_railsdav_url("") do
      call = screening_call
      assert_no_enqueued_jobs only: RailsdavCallEventJob do
        call.update!(status: :legit)
      end
    end
  end

  test "a failure while reporting the call never fails the status update" do
    call = screening_call
    original = RailsdavCallEventJob.method(:maybe_enqueue)
    RailsdavCallEventJob.define_singleton_method(:maybe_enqueue) { |_call, **| raise "queue down" }
    begin
      assert_nothing_raised { call.update!(status: :legit) }
    ensure
      RailsdavCallEventJob.define_singleton_method(:maybe_enqueue, original)
    end
    assert_equal "legit", call.reload.status
  end

  private

  def screening_call
    tenants(:default).calls.create!(
      call_sid: "call-event-hook-1", call_control_id: "call-event-hook-1",
      from_number: "+393331234567", to_number: "+390123456789",
      status: :screening, flow_state: "screening_recording"
    )
  end

  def with_railsdav_url(url)
    prev_url   = ENV["RAILSDAV_API_URL"]
    prev_token = ENV["RAILSDAV_API_TOKEN"]
    ENV["RAILSDAV_API_URL"]   = url
    ENV["RAILSDAV_API_TOKEN"] = "test-railsdav-token"
    yield
  ensure
    ENV["RAILSDAV_API_URL"]   = prev_url
    ENV["RAILSDAV_API_TOKEN"] = prev_token
  end
end
