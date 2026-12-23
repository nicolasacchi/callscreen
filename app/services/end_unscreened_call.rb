# A caller blocked while the phone rings must not reach it, nor the voicemail.
class EndUnscreenedCall
  # The phone rings or a message is being taken.
  FLOW_STATES = %w[transfer_dialing voicemail_answering voicemail_prompt_playing recording].freeze

  # State and status change in one statement, so a webhook racing for the same
  # call finds it over; the hangup itself can already bring in recording.saved.
  def self.call(call)
    was = call.reload.status
    return unless Call.where(id: call.id, flow_state: FLOW_STATES)
                      .update_all(flow_state: "done", status: Call.statuses[:spam], updated_at: Time.current).positive?
    CallControlClient.new.hangup(call.call_control_id)
    # update_all skipped Call's after_commit status report.
    RailsdavCallEventJob.maybe_enqueue(call.reload, was: was)
  end
end
