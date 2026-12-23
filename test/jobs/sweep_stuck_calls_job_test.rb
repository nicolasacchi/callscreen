require "test_helper"

class SweepStuckCallsJobTest < ActiveJob::TestCase
  setup { @tenant = tenants(:default) }

  test "finalizes a call stranded mid-flow and hangs it up" do
    hangup = stub_request(:post, %r{api\.telnyx\.com/v2/calls/.+/actions/hangup})
             .to_return(status: 200, body: "{}")
    stuck = @tenant.calls.create!(
      call_sid: "v3:stuck-1", call_control_id: "v3:stuck-1",
      from_number: "+390000000001", status: :screening, flow_state: "screening_recording"
    )
    stuck.update_columns(updated_at: 30.minutes.ago)

    SweepStuckCallsJob.new.perform

    assert_equal "done", stuck.reload.flow_state
    assert_requested hangup
  end

  test "leaves recent and already-done calls untouched" do
    recent = @tenant.calls.create!(
      call_sid: "v3:recent-1", call_control_id: "v3:recent-1",
      from_number: "+390000000002", status: :screening, flow_state: "screening_recording"
    )
    done = @tenant.calls.create!(
      call_sid: "v3:done-1", call_control_id: "v3:done-1",
      from_number: "+390000000003", status: :completed, flow_state: "done"
    )
    done.update_columns(updated_at: 30.minutes.ago)

    # No hangup stub: if the sweep touched either call, WebMock would raise.
    SweepStuckCallsJob.new.perform

    assert_equal "screening_recording", recent.reload.flow_state
    assert_equal "done", done.reload.flow_state
  end

  test "does NOT hang up a long-running bridged call" do
    # A connected transfer is moved to "bridged" by call.bridged; that
    # conversation runs arbitrarily long and fires no webhook on this leg, so
    # the sweep must leave it alone.
    bridged = @tenant.calls.create!(
      call_sid: "v3:bridged-1", call_control_id: "v3:bridged-1",
      from_number: "+390000000004", status: :legit, flow_state: "bridged"
    )
    bridged.update_columns(updated_at: 30.minutes.ago)

    # No hangup stub: a hangup attempt would raise on the unstubbed POST.
    SweepStuckCallsJob.new.perform

    assert_equal "bridged", bridged.reload.flow_state
  end

  test "hangs up a transfer stuck in transfer_dialing (never bridged)" do
    # A transfer accepted by Telnyx but never connected stays transfer_dialing
    # with no further event — previously stranded forever. Now sweepable.
    hangup = stub_request(:post, %r{api\.telnyx\.com/v2/calls/.+/actions/hangup})
             .to_return(status: 200, body: "{}")
    stuck = @tenant.calls.create!(
      call_sid: "v3:dialing-1", call_control_id: "v3:dialing-1",
      from_number: "+390000000005", status: :legit, flow_state: "transfer_dialing",
      routing: { "disposition" => "ring", "ring" => "ringing" }
    )
    stuck.update_columns(updated_at: 30.minutes.ago)

    SweepStuckCallsJob.new.perform

    assert_equal "done", stuck.reload.flow_state
    assert_equal "no_answer", stuck.ring_result, "a finished call must not read as still ringing"
    assert_equal "unknown", stuck.status
    assert_requested hangup
  end

  test "a swept ringing call is pushed as missed only if nobody was told it was ringing" do
    stub_request(:post, %r{api\.telnyx\.com/v2/calls/.+/actions/hangup}).to_return(status: 200, body: "{}")
    { "told" => {}, "not-told" => { "ring_push" => "failed" } }.each do |name, push|
      @tenant.calls.create!(
        call_sid: "v3:#{name}", call_control_id: "v3:#{name}", from_number: "+390000000007", status: :legit,
        flow_state: "transfer_dialing", routing: { "disposition" => "ring", "ring" => "ringing", **push }
      ).update_columns(updated_at: 30.minutes.ago)
    end

    assert_enqueued_with(job: NotifyJob, args: [ Call.find_by!(call_sid: "v3:not-told").id ]) do
      assert_enqueued_jobs(1, only: NotifyJob) { SweepStuckCallsJob.new.perform }
    end
  end

  test "hangs up a voicemail call that never got to the recording, but not one being recorded" do
    hangup = stub_request(:post, %r{api\.telnyx\.com/v2/calls/v3:vm-.+/actions/hangup})
             .to_return(status: 200, body: "{}")
    calls = %w[voicemail_answering voicemail_prompt_playing recording].map do |state|
      @tenant.calls.create!(
        call_sid: "v3:vm-#{state}", call_control_id: "v3:vm-#{state}",
        from_number: "+390000000006", status: :recording, flow_state: state
      ).tap { |call| call.update_columns(updated_at: 11.minutes.ago) }
    end

    SweepStuckCallsJob.new.perform

    assert_equal %w[done done recording], calls.map { |call| call.reload.flow_state }
    assert_requested hangup, times: 2
  end
end
