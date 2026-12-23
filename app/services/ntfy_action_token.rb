# Signs short-lived tokens that authorize a one-shot mutation triggered
# from an ntfy notification button (`policy_<value>`, `not_spam`, `mark_spam`,
# `handled`, `report_spam_globally`). The token binds the call_id and action together;
# tampering with either part of the URL breaks the signature.
class NtfyActionToken
  PURPOSE    = "ntfy_action".freeze
  # A leaked/forwarded notification URL stays actionable until expiry; 48h is a
  # realistic triage window and limits the replay blast radius (SEC-1).
  EXPIRES_IN = 48.hours

  def self.encode(call_id:, action:)
    verifier.generate(
      { call_id: call_id, action: action.to_s },
      expires_in: EXPIRES_IN,
      purpose:    PURPOSE
    )
  end

  def self.decode(token)
    return {} if token.blank?
    payload = verifier.verified(token.to_s, purpose: PURPOSE)
    payload.is_a?(Hash) ? payload.symbolize_keys : {}
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    {}
  end

  def self.verifier
    Rails.application.message_verifier(:ntfy_actions)
  end
end
