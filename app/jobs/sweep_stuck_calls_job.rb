# Finalizes calls stranded mid-flow. Outbound Call Control commands are
# best-effort (CallControlClient swallows errors so the webhook always 200s);
# if a command silently fails — Telnyx 5xx, our 5 s timeout — the call's
# flow_state advanced as if it succeeded but Telnyx never fires the follow-up
# event, so the leg hangs until the caller gives up. This sweep hangs up and
# marks done any non-terminal call that hasn't moved in a while, so a dropped
# command can't leave a caller in dead air indefinitely.
class SweepStuckCallsJob < ApplicationJob
  queue_as :default

  STUCK_AFTER = 10.minutes

  # Only these states indicate a dropped outbound command left the caller in
  # dead air with no follow-up event coming. We deliberately do NOT sweep
  # "bridged" (the caller is connected to the operator on a separate leg — that
  # conversation can run arbitrarily long and fires no webhook on this row) or
  # "recording" (a voicemail can run up to max_recording_seconds).
  # Sweeping those would cut off live, legitimate calls.
  #
  # "transfer_dialing" IS swept: within timeout_secs (~15s) either call.bridged
  # or the hangup of the dialled leg moves the call on, so one still ringing past
  # the cutoff lost that event.
  #
  # A swept voicemail call keeps status :recording without a recording_url, which
  # ReconcileStuckScreeningsJob then reports as a missed call.
  SWEEPABLE_STATES = %w[
    answered
    screening_prompt_playing
    screening_recording
    transfer_dialing
    voicemail_answering
    voicemail_prompt_playing
    hanging_up_after_speak
    spam_disclose_playing
    troll_playing
  ].freeze

  def perform(stuck_after: STUCK_AFTER)
    cutoff = stuck_after.ago
    Call.where(flow_state: SWEEPABLE_STATES)
        .where(hung_up_at: nil)
        .where(updated_at: ..cutoff)
        .find_each do |call|
      Rails.logger.warn("SweepStuckCallsJob: finalizing stuck call #{call.id} (flow_state=#{call.flow_state}, age=#{(Time.current - call.updated_at).to_i}s)")
      CallControlClient.new.hangup(call.call_control_id) if call.call_control_id.present?
      close(call)
    end
  end

  private

  def close(call)
    unanswered_ring = call.flow_state == "transfer_dialing"
    if unanswered_ring
      call.routing = call.routing_with_ring("no_answer")
      call.status  = :unknown if call.legit?
    end
    call.update!(flow_state: "done")
    NotifyJob.perform_later(call.id) if unanswered_ring && call.unknown? && call.ring_push_failed?
  end
end
