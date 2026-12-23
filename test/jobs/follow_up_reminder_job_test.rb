require "test_helper"
require_relative "../support/ntfy_push_helper"

class FollowUpReminderJobTest < ActiveJob::TestCase
  include NtfyPushHelper

  OTHER_URL = "http://ntfy.other.test/calls".freeze
  EVENING = ActiveSupport::TimeZone["Europe/Rome"].local(2026, 12, 21, 19)

  setup do
    Call.delete_all
    NtfyNotifier.reset_failure_count!
    @owner = tenants(:default)
    @owner.update_columns(admin_locale: "it", follow_up_hour: 19, time_zone: "Europe/Rome")
    @other = tenants(:other)
    @other.update_columns(follow_up_hour: nil)
    @pushes = capture_pushes
  end

  test "names at most three callers with their reason, then how many more, and opens the list" do
    left_message(at: EVENING - 1.hour, from: contacts(:regular).phone, contact: contacts(:regular), voicemail_transcript: "Per la cena")
    2.times { |i| left_message(at: EVENING - (2 + i).hours, from: "+393337770002", voicemail_transcript: "Consegna #{i}") }
    left_message(at: EVENING - 4.hours, from: "anonymous", status: :voicemail)
    2.times { |i| left_message(at: EVENING - 5.hours, from: "+39333777010#{i}") }

    remind_at(EVENING)

    push = @pushes.sole
    assert_equal "📞 5 persone da richiamare", push_title(push)
    assert_equal [ "• Mario Rossi: Per la cena", "• +393337770002: Consegna 0",
                   "• Numero nascosto: Trascrizione non disponibile: ascolta la registrazione.", "e altre 2" ], push_lines(push)
    assert_equal "#{NtfyNotifier.app_url}/admin/calls/to_call_back", push.headers["Click"]
  end

  test "says who a stranger claims to be, marked as a claim" do
    left_message(at: EVENING - 1.hour, voicemail_transcript: "Per la caldaia",
                 external_lookup_meta: { "origin" => "caller", "name" => "Idraulica Bruni" },
                 ai_classification: { "caller_name" => "Paolo Bruni", "caller_org" => "Idraulica Bruni" })
    remind_at(EVENING)

    assert_equal [ "• +393337770001 · Possibile identità (non verificata): Idraulica Bruni · Si presenta come: Paolo Bruni",
                   "  Per la caldaia" ], push_lines(@pushes.sole)
  end

  test "sends only at the hour the owner chose, in their time zone" do
    @owner.update_columns(time_zone: "America/New_York", follow_up_hour: 8)
    left_message(at: EVENING - 1.day)
    new_york = ActiveSupport::TimeZone["America/New_York"]

    remind_at(new_york.local(2026, 12, 21, 7))
    remind_at(EVENING)
    assert_empty @pushes
    remind_at(new_york.local(2026, 12, 22, 8))
    assert_equal 1, @pushes.size
  end

  test "keeps to the owner's clock when daylight saving changes" do
    { [ 2026, 10, 25 ] => 18, [ 2027, 3, 28 ] => 17 }.each do |day, utc_hour|
      Call.delete_all
      @pushes.clear
      due = Time.utc(*day, utc_hour)
      left_message(at: due - 2.hours)
      remind_at(due - 1.hour)
      assert_empty @pushes, day.inspect
      remind_at(due)
      assert_equal 1, @pushes.size, day.inspect
    end
  end

  test "an hour that daylight saving skips or repeats still brings one reminder" do
    @owner.update_columns(follow_up_hour: 2)
    [ Time.utc(2026, 10, 24, 22), Time.utc(2027, 3, 27, 22) ].each do |start|
      Call.delete_all
      @pushes.clear
      left_message(at: start - 1.hour)
      8.times { |hours| remind_at(start + hours.hours) }
      assert_equal 1, @pushes.size, start.inspect
    end
  end

  test "a second run on the same evening sends nothing, also after a restart" do
    left_message(at: EVENING - 1.hour)
    remind_at(EVENING)
    remind_at(EVENING + 5.minutes)
    remind_at(EVENING + 1.hour)
    assert_equal 1, @pushes.size
  end

  test "a run missed during a restart is made up for the same evening, but not at night" do
    left_message(at: EVENING - 1.hour)
    remind_at(EVENING + 4.hours)
    assert_empty @pushes
    remind_at(EVENING + 1.day + 1.hour)
    assert_equal 1, @pushes.size
  end

  test "a reminder that arrives in the quiet hours makes no sound" do
    @owner.update_columns(follow_up_hour: 21, quiet_from_hour: 22, quiet_to_hour: 7)
    left_message(at: EVENING - 1.hour)
    remind_at(EVENING + 2.hours)
    remind_at(EVENING + 1.day + 4.hours)
    assert_equal %w[default low], @pushes.map { |push| push.headers["Priority"] }
  end

  test "stops after three evenings, also when one of them was late" do
    left_message(at: EVENING + 30.minutes)
    remind_at(EVENING + 1.hour)
    assert_empty @pushes, "what came after the hour is for the next evening"

    6.times { |days| remind_at(EVENING + (days + 1).days) }
    assert_equal 3, @pushes.size
  end

  test "nothing is sent when nobody is waiting, or when the owner wants no reminder" do
    left_message(at: EVENING - 1.hour).handle!
    remind_at(EVENING)

    left_message(at: EVENING + 1.hour)
    @owner.update_columns(follow_up_hour: nil)
    remind_at(EVENING + 1.day)
    assert_empty @pushes
  end

  test "two owners get their own callers, at their own address, in their language" do
    @other.update_columns(follow_up_hour: 19, time_zone: "Europe/Rome", ntfy_url: OTHER_URL, admin_locale: "en")
    theirs = capture_pushes(OTHER_URL)
    left_message(at: EVENING - 1.hour, voicemail_transcript: "per il primo")
    left_message(at: EVENING - 1.hour, owner: @other, voicemail_transcript: "for the second")

    remind_at(EVENING)

    assert_equal [ "• +393337770001: per il primo" ], push_lines(@pushes.sole)
    assert_equal "📞 One person to call back", push_title(theirs.sole)
    assert_equal [ "• +393337770001: for the second" ], push_lines(theirs.sole)
  end

  test "an owner without an address of their own never reaches the operator's phone" do
    @other.update_columns(follow_up_hour: 19, ntfy_url: nil)
    left_message(at: EVENING - 1.hour, owner: @other)
    remind_at(EVENING)
    @other.update_columns(ntfy_url: "disabled")
    remind_at(EVENING)
    assert_empty @pushes
  end

  test "a reminder the push server refused is tried again until it arrives, once" do
    left_message(at: EVENING - 1.hour)
    push = stub_request(:post, ENV["NTFY_URL"]).to_return({ status: 503 }, { status: 503 }, { status: 200 })
    remind_at(EVENING)
    remind_at(EVENING + 1.hour)
    assert_requested push, times: 3
  end

  private

  # Retries included, without their waiting time.
  def remind_at(time)
    travel_to(time) { perform_enqueued_jobs { FollowUpReminderJob.perform_now } }
  end

  def left_message(at:, owner: @owner, from: "+393337770001", status: :completed, **attributes)
    id = "reminder-#{SecureRandom.hex(6)}"
    owner.calls.create!(call_sid: id, call_control_id: id, from_number: from, status: status, flow_state: "done",
                        recording_url: "https://example.com/1.wav", created_at: at, **attributes)
  end
end
