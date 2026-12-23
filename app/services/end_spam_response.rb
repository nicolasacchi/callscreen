# A caller the owner clears while the spam response still plays must not keep
# listening to it.
class EndSpamResponse
  FLOW_STATES = %w[spam_disclose_playing troll_playing].freeze

  def self.call(call)
    return unless FLOW_STATES.include?(call.flow_state)
    return if call.call_control_id.blank?
    CallControlClient.new.hangup(call.call_control_id)
    call.update!(flow_state: "done")
  end
end
