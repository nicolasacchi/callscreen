require "test_helper"

class WeeklyDigestJobTest < ActiveJob::TestCase
  OTHER_URL = "http://ntfy.other.test/calls".freeze

  setup do
    Call.delete_all
    NtfyNotifier.reset_failure_count!
    @owner = tenants(:default)
    @other = tenants(:other)
    @pushes = []
    [ ENV["NTFY_URL"], OTHER_URL ].each do |url|
      stub_request(:post, url).to_return do |request|
        @pushes << request
        { status: 200 }
      end
    end
  end

  test "counts the calls of the last seven days" do
    add_call(status: :completed, routing: { "disposition" => "ring", "ring" => "answered" }, telnyx_cost_usd: 0.1)
    add_call(status: :completed, routing: { "disposition" => "ring", "ring" => "no_answer" },
             recording_url: "https://example.com/1.wav", telnyx_cost_usd: 0.04)
    add_call(status: :voicemail, routing: { "disposition" => "voicemail" }, recording_url: "https://example.com/2.wav")
    add_call(status: :legit, routing: { "disposition" => "screen" }, recording_url: "https://example.com/3.wav")
    add_call(status: :unknown, routing: { "disposition" => "screen" }, recording_url: "https://example.com/silent.wav")
    add_call(status: :spam, routing: { "disposition" => "screen" }, recording_url: "https://example.com/4.wav")
    add_call(status: :spam, routing: { "disposition" => "spam" })
    add_call(status: :spam, routing: { "disposition" => "spam" }, created_at: 8.days.ago)

    deliver_digests

    assert_equal 1, @pushes.size
    push = @pushes.first
    assert_includes title(push), "Your week: 7 calls"
    assert_equal [ "Let through: 2", "Messages left: 3", "Messages still open: 3", "Screened: 3", "Spam stopped: 2", "Cost: $0.14" ],
                 body(push).lines(chomp: true)
    assert_equal "#{NtfyNotifier.app_url}/admin/calls", push.headers["Click"]
  end

  test "counts only the messages of this week that are still open, and says nothing when none is" do
    message = { status: :completed, recording_url: "https://example.com/1.wav" }
    add_call(**message, from: "+393330000001")
    done = add_call(**message, from: "+393330000002")
    add_call(**message, from: "+393330000003", created_at: 9.days.ago)
    done.handle!

    deliver_digests
    assert_includes body(@pushes.last), "Messages left: 2\nMessages still open: 1\n"

    Call.find_each(&:handle!)
    travel(1.week) do
      add_call
      deliver_digests
    end
    assert_equal 2, @pushes.size
    refute_includes body(@pushes.last), "still open"
  end

  test "names at most five blocked numbers that kept calling, those who called most first" do
    blocked = { status: :spam, ai_classification_source: "blacklist", routing: { "disposition" => "spam" } }
    6.times { |i| add_call(**blocked, from: "+39333000020#{i}") }
    2.times { add_call(**blocked, from: "+393330000204") }
    2.times { add_call(**blocked, ai_classification_source: "railsdav", from: contacts(:spammer).phone, contact: contacts(:spammer)) }
    contacts(:spammer).update!(name: "Call center")
    # Announced by a push of their own.
    3.times { add_call(**blocked, ai_classification_source: "llm", from: "+393330000300") }
    4.times { add_call(**blocked, tenant: @other, from: "+393330000301") }

    deliver_digests

    lines = body(@pushes.sole).lines(chomp: true)
    start = lines.index("Blocked, but kept calling:")
    assert_equal [ "• +393330000204 (3)", "• Call center (2)", "• +393330000200 (1)", "• +393330000201 (1)",
                   "• +393330000202 (1)", "Cost: $0.00" ], lines[(start + 1)..]
  end

  test "names who called more than once and never got through or left a message" do
    2.times { add_call(from: contacts(:regular).phone, contact: contacts(:regular)) }
    3.times { add_call(from: "+393330000001") }
    add_call(from: "+393330000002")
    2.times { add_call(from: "+393330000003") }
    add_call(from: "+393330000003", status: :legit, recording_url: "https://example.com/1.wav")
    2.times { add_call(from: "+393330000004") }
    add_call(from: "+393330000004", status: :completed, routing: { "disposition" => "ring", "ring" => "answered" })
    2.times { add_call(from: "+393330000005", status: :spam) }
    2.times { add_call(from: "anonymous") }
    3.times { add_call(from: "+393330000006") }
    add_call(from: "+393330000006", status: :spam, ai_classification_source: "rate_limit")

    deliver_digests

    listed = body(@pushes.first).lines(chomp: true).select { |line| line.start_with?("•") }
    assert_equal [ "• +393330000006 (4)", "• +393330000001 (3)", "• Mario Rossi (2)" ], listed
  end

  test "lists at most five people" do
    7.times { |i| 2.times { add_call(from: "+39333000010#{i}") } }

    deliver_digests

    assert_equal 5, body(@pushes.first).lines.count { |line| line.start_with?("•") }
  end

  test "each owner gets their own numbers, in their language, at their address" do
    @other.update_columns(ntfy_url: OTHER_URL, admin_locale: "it")
    add_call
    add_call(tenant: @other, status: :spam, telnyx_cost_usd: 0.5)

    deliver_digests

    assert_equal 2, @pushes.size
    push = @pushes.find { |request| request.uri.host == "ntfy.other.test" }
    assert_includes title(push), "La tua settimana: 1 chiamata"
    assert_includes body(push), "Spam fermato: 1"
    assert_includes body(push), "Costo: 0,50 $"
  end

  test "a week without calls sends nothing" do
    add_call(created_at: 8.days.ago)

    deliver_digests

    assert_empty @pushes
  end

  test "owners who are inactive, opted out or without an address get nothing" do
    add_call(tenant: @other)
    deliver_digests

    @other.update_columns(ntfy_url: "disabled")
    deliver_digests

    @other.update_columns(ntfy_url: OTHER_URL, active: false)
    deliver_digests

    assert_empty @pushes
  end

  test "a digest the push server refused is tried again until it arrives" do
    add_call
    push = stub_request(:post, ENV["NTFY_URL"]).to_return({ status: 503 }, { status: 503 }, { status: 200 })

    deliver_digests

    assert_requested push, times: 3
  end

  test "an address that fails does not keep the digest from the other owners" do
    @other.update_columns(ntfy_url: OTHER_URL)
    add_call
    add_call(tenant: @other)
    stub_request(:post, ENV["NTFY_URL"]).to_return(status: 503)

    deliver_digests

    assert_equal [ "ntfy.other.test" ], @pushes.map { |request| request.uri.host }
  end

  test "a second run in the same week sends nothing, the next week does" do
    add_call
    2.times { deliver_digests }
    assert_equal 1, @pushes.size

    travel(7.days) do
      add_call
      deliver_digests
    end
    assert_equal 2, @pushes.size
  end

  test "a run delayed past midnight still sends the week it was due for, and the next one too" do
    @owner.update_columns(quiet_from_hour: 22, quiet_to_hour: 7, time_zone: "Europe/Rome")
    sunday = Time.zone.local(2026, 12, 20, 18, 30)
    travel_to(sunday - 1.hour) { add_call }
    travel_to(sunday + 8.hours) do
      add_call
      late = WeeklyDigestJob.new
      late.enqueued_at = sunday
      perform_enqueued_jobs { late.perform_now }
    end
    assert_includes title(@pushes.sole), "Your week: 1 call"
    assert_equal "low", @pushes.sole.headers["Priority"], "no sound at night"

    travel_to(sunday + 7.days) { deliver_digests }
    assert_equal 2, @pushes.size
  end

  private

  # Retries included, without their waiting time.
  def deliver_digests
    perform_enqueued_jobs { WeeklyDigestJob.perform_now }
  end

  def add_call(from: "+393339999999", tenant: @owner, status: :unknown, **attributes)
    id = "digest-#{SecureRandom.hex(6)}"
    tenant.calls.create!(call_sid: id, call_control_id: id, from_number: from, status: status, **attributes)
  end

  def title(push) = push.headers["Title"].dup.force_encoding("UTF-8")

  def body(push) = push.body.dup.force_encoding("UTF-8")
end
