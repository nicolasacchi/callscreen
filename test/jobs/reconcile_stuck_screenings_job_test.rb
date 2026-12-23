require "test_helper"

class ReconcileStuckScreeningsJobTest < ActiveJob::TestCase
  setup { @tenant = tenants(:default) }

  def stranded(sid, **attrs)
    call = @tenant.calls.create!(
      call_sid: sid, call_control_id: sid, from_number: "+390000000000",
      status: :screening, recording_url: "https://x/#{sid}.wav",
      flow_state: "hanging_up_after_speak", **attrs
    )
    call.update_columns(created_at: 20.minutes.ago)
    call
  end

  test "re-enqueues ScreeningJob for a stranded screening (recording present, unnotified, old)" do
    stranded("rs-1")
    assert_enqueued_jobs 1, only: ScreeningJob do
      ReconcileStuckScreeningsJob.new.perform
    end
  end

  test "leaves a recent screening alone (still within the cutoff)" do
    @tenant.calls.create!(call_sid: "rs-2", call_control_id: "rs-2", from_number: "+390000000002",
                          status: :screening, recording_url: "https://x/a.wav")
    assert_no_enqueued_jobs only: ScreeningJob do
      ReconcileStuckScreeningsJob.new.perform
    end
  end

  test "leaves an already-notified screening alone" do
    stranded("rs-3", notified_at: Time.current)
    assert_no_enqueued_jobs only: ScreeningJob do
      ReconcileStuckScreeningsJob.new.perform
    end
  end

  test "leaves a recent (within-cutoff) no-recording screening alone" do
    @tenant.calls.create!(call_sid: "rs-4", call_control_id: "rs-4", from_number: "+390000000004",
                          status: :screening, recording_url: nil)
    assert_no_enqueued_jobs only: NotifyJob do
      ReconcileStuckScreeningsJob.new.perform
    end
  end

  test "finalizes a recent recording-less stuck screening as :unknown and notifies (abandoned at screening)" do
    call = @tenant.calls.create!(call_sid: "rs-4a", call_control_id: "rs-4a", from_number: "+390000000041",
                                 status: :screening, recording_url: nil)
    call.update_columns(created_at: 20.minutes.ago)
    assert_enqueued_jobs 1, only: NotifyJob do
      ReconcileStuckScreeningsJob.new.perform
    end
    assert_equal "unknown", call.reload.status
  end

  test "finalizes a STALE recording-less stuck screening silently (drains backlog, no push)" do
    call = @tenant.calls.create!(call_sid: "rs-4b", call_control_id: "rs-4b", from_number: "+390000000042",
                                 status: :screening, recording_url: nil)
    call.update_columns(created_at: 3.hours.ago)
    assert_no_enqueued_jobs only: NotifyJob do
      ReconcileStuckScreeningsJob.new.perform
    end
    assert_equal "unknown", call.reload.status
  end

  def voicemail_without_message(sid, flow_state:, age:, **attrs)
    call = @tenant.calls.create!(call_sid: sid, call_control_id: sid, from_number: "+390000000050",
                                 status: :recording, flow_state: flow_state, **attrs)
    call.update_columns(created_at: age.ago, updated_at: age.ago)
    call
  end

  test "a voicemail that ended without a message is reported as a missed call" do
    call = voicemail_without_message("rs-vm-1", flow_state: "done", age: 20.minutes)
    assert_enqueued_jobs 1, only: NotifyJob do
      2.times { ReconcileStuckScreeningsJob.new.perform }
    end
    assert_equal "unknown", call.reload.status
  end

  test "a voicemail whose hangup event was lost is closed and reported" do
    call = voicemail_without_message("rs-vm-2", flow_state: "recording", age: 20.minutes)
    hangup = stub_request(:post, "https://api.telnyx.com/v2/calls/rs-vm-2/actions/hangup").to_return(status: 200, body: "{}")
    assert_enqueued_jobs 1, only: NotifyJob do
      ReconcileStuckScreeningsJob.new.perform
    end
    assert_requested hangup # the caller may still be on the line
    assert_equal %w[unknown done], [ call.reload.status, call.flow_state ]
  end

  test "a long voicemail is left alone while it records and while its file is on the way" do
    recording = voicemail_without_message("rs-vm-3", flow_state: "recording", age: 11.minutes)
    just_ended = voicemail_without_message("rs-vm-4", flow_state: "done", age: 11.minutes)
    just_ended.update_columns(updated_at: 1.minute.ago)

    assert_no_enqueued_jobs only: NotifyJob do
      ReconcileStuckScreeningsJob.new.perform
    end
    assert_equal %w[recording recording], [ recording, just_ended ].map { |call| call.reload.status }
  end

  test "leaves an already-classified call alone" do
    call = @tenant.calls.create!(call_sid: "rs-5", call_control_id: "rs-5", from_number: "+390000000005",
                                 status: :legit, recording_url: "https://x/a.wav")
    call.update_columns(created_at: 20.minutes.ago)
    assert_no_enqueued_jobs only: ScreeningJob do
      ReconcileStuckScreeningsJob.new.perform
    end
  end

  test "a stale recording-present screening is finalized :voicemail, NOT re-enqueued (expired-download guard)" do
    # Older than RECORDING_FRESH_WITHIN: re-downloading the expired Telnyx URL
    # would 403 and pollute the dead set, so finalize directly instead.
    call = @tenant.calls.create!(call_sid: "rs-6", call_control_id: "rs-6", from_number: "+390000000006",
                                 status: :screening, recording_url: "https://x/stale.wav")
    call.update_columns(created_at: 30.hours.ago)
    assert_no_enqueued_jobs only: ScreeningJob do
      ReconcileStuckScreeningsJob.new.perform
    end
    assert_equal "voicemail", call.reload.status
  end
end
