require "test_helper"

class RepeatedCallsTest < ActiveSupport::TestCase
  NUMBER = "+393337778899"

  setup do
    @tenant = tenants(:default)
    @now = Time.current
  end

  test "a single call is not a repeated one" do
    assert_nil RepeatedCalls.for(call_at(0))
  end

  test "counts the call itself and the minutes since the first one" do
    call_at(6)
    call_at(2)
    repeated = RepeatedCalls.for(call_at(0))

    assert_equal 3, repeated.count
    assert_equal 6, repeated.minutes
  end

  test "ten calls in a row are loud at the second, fourth and eighth" do
    calls = 9.downto(0).map { |minutes| call_at(minutes) }

    assert_equal [ 2, 4, 8 ], calls.map { |call| RepeatedCalls.for(call) }.select { |repeated| repeated&.loud? }.map(&:count)
    assert_equal 9, RepeatedCalls.for(calls[8]).count
  end

  test "a caller who tries every nine minutes is loud once" do
    calls = [ 45, 36, 27, 18, 9, 0 ].map { |minutes| call_at(minutes) }

    assert_equal [ nil, true, false, false, false, false ], calls.map { |call| RepeatedCalls.for(call)&.loud? }
  end

  test "after eleven minutes it is a new attempt" do
    call_at(11)

    assert_nil RepeatedCalls.for(call_at(0))
  end

  test "a later call does not change what an earlier one was" do
    first = call_at(5)
    call_at(0)

    assert_nil RepeatedCalls.for(first)
  end

  test "a conversation in between starts the count afresh" do
    call_at(8)
    call_at(6)
    answered = call_at(5, status: :legit, routing: { "disposition" => "ring", "ring" => "answered" })
    again = call_at(3)

    assert_nil RepeatedCalls.for(answered)
    assert_nil RepeatedCalls.for(again)
    assert_equal 2, RepeatedCalls.for(call_at(0)).count
  end

  test "a phone that rang in vain counts as unanswered" do
    call_at(3, routing: { "disposition" => "ring", "ring" => "no_answer" })

    assert_equal 2, RepeatedCalls.for(call_at(0)).count
  end

  test "withheld callers are not one insistent caller" do
    call_at(3, from_number: "anonymous")

    assert_nil RepeatedCalls.for(call_at(0, from_number: "anonymous"))
  end

  test "calls to another owner do not count" do
    call_at(3, tenant: tenants(:other))

    assert_nil RepeatedCalls.for(call_at(0))
  end

  test "a call centre that redials is not urgent, also when it hangs up the second time" do
    call_at(3, **llm_spam(0.95))

    assert_nil RepeatedCalls.for(call_at(1, **llm_spam(0.95)))
    assert_nil RepeatedCalls.for(call_at(0))
  end

  test "an unsure spam verdict does not hide an insistent caller" do
    call_at(3, **llm_spam(0.6))

    assert_equal 2, RepeatedCalls.for(call_at(0)).count
  end

  test "a number rejected by a rule or a block is not urgent" do
    call_at(3, status: :spam, ai_classification_source: "rule", ai_classification: { "confidence" => 1.0 })
    assert_nil RepeatedCalls.for(call_at(0))

    contact = @tenant.contacts.create!(phone: "+393337770000", blacklisted: true)
    call_at(3, from_number: contact.phone, contact: contact)
    assert_nil RepeatedCalls.for(call_at(0, from_number: contact.phone, contact: contact))
  end

  test "several reports on the shared list make a number spam, a single one does not" do
    call_at(3)
    reported = ->(count) { { spam_global: true, external_lookup_meta: { "spam_metadata" => { "report_count" => count } } } }

    assert_nil RepeatedCalls.for(call_at(1, **reported.(5)))
    assert_equal 3, RepeatedCalls.for(call_at(0, **reported.(1))).count
  end

  test "the shared list has no say about a contact the owner saved" do
    call_at(3)
    call = call_at(0, spam_global: true, external_lookup_meta: { "contact_id" => 7, "via" => "own", "spam_metadata" => { "report_count" => 5 } })

    assert_equal 2, RepeatedCalls.for(call).count
  end

  test "the owner's latest verdict about the number counts, however old the call" do
    old = call_at(3.days.in_minutes)
    AuditLog.record(action: "mark_spam", subject: old, tenant: @tenant)
    call_at(3)
    call = call_at(0)
    assert_nil RepeatedCalls.for(call)

    AuditLog.record(action: "mark_legit", subject: old, tenant: @tenant)
    assert_equal 2, RepeatedCalls.for(call).count
  end

  test "a block the owner has lifted since does not count" do
    old = call_at(3.days.in_minutes)
    AuditLog.record(action: "block_number", subject: old, tenant: @tenant)
    call_at(3)

    assert_equal 2, RepeatedCalls.for(call_at(0)).count
  end

  test "calls rejected by the burst limit are attempts, not spam" do
    3.downto(1) { |minutes| call_at(minutes, **rate_limited) }

    repeated = RepeatedCalls.for(call_at(0, **rate_limited))
    assert_equal 4, repeated.count
    assert repeated.loud?
  end

  test "a call over the burst limit speaks against nobody without an earlier spam verdict" do
    call_at(3)
    call_at(2, **rate_limited)
    assert RepeatedCalls.only_too_frequent?(call_at(0, **rate_limited))
    refute RepeatedCalls.only_too_frequent?(call_at(0, **llm_spam(0.95)))
    refute RepeatedCalls.only_too_frequent?(call_at(0))
  end

  test "an earlier spam verdict makes a call over the burst limit spam, until the owner clears the number" do
    old = call_at(3.days.in_minutes, **llm_spam(0.6))
    call_at(3)
    call = call_at(0, **rate_limited)
    refute RepeatedCalls.only_too_frequent?(call)
    assert_nil RepeatedCalls.for(call)

    AuditLog.record(action: "mark_legit", subject: old, tenant: @tenant)
    assert RepeatedCalls.only_too_frequent?(call)
    assert_equal 2, RepeatedCalls.for(call).count
  end

  test "calls rejected while the number was blocked say nothing once the block is lifted" do
    call_at(3.days.in_minutes, status: :spam, ai_classification_source: "blacklist", ai_classification: { "confidence" => 1.0 })

    assert RepeatedCalls.only_too_frequent?(call_at(0, **rate_limited))
  end

  private

  def call_at(minutes_ago, tenant: @tenant, **attrs)
    tenant.calls.create!({ call_sid: "repeated-#{SecureRandom.hex(6)}", from_number: NUMBER, status: :unknown,
                           flow_state: "done", created_at: @now - minutes_ago.minutes }.merge(attrs))
  end

  def llm_spam(confidence)
    { status: :spam, ai_classification_source: "llm", ai_classification: { "classification" => "spam", "confidence" => confidence } }
  end

  def rate_limited
    { status: :spam, ai_classification_source: "rate_limit", ai_classification: { "classification" => "spam", "confidence" => 1.0 } }
  end
end
