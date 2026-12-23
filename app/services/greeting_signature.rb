# Signs cloned-voice greeting URLs. Kokoro/Chatterbox catalog voices are served
# publicly (they're generic TTS voices), but a tenant's CLONED voice (_t<id>)
# is the operator's own voice and is treated as sensitive elsewhere (the
# spam-response path deliberately never plays it to known-bad callers, to avoid
# handing a clean voice sample to a fraudster). So cloned-voice greeting URLs
# carry a signature that GreetingsController verifies — Telnyx can fetch the
# exact URL we generated, but the file can't be harvested by guessing
# slug/tenant-id/tone. The signature binds the path triple, so a token for one
# greeting can't be replayed for another.
class GreetingSignature
  # v2: signatures made under the first purpose carried no expiry and would
  # verify forever.
  PURPOSE = "greeting_audio_v2".freeze
  # A URL is generated for each playback and fetched by Telnyx right away; one
  # that surfaces later in a log must no longer serve the operator's voice.
  VALID_FOR = 15.minutes

  def self.encode(slug:, voice:, tone:)
    verifier.generate(payload(slug, voice, tone), purpose: PURPOSE, expires_in: VALID_FOR)
  end

  def self.valid?(token, slug:, voice:, tone:)
    return false if token.blank?
    verifier.verified(token.to_s, purpose: PURPOSE) == payload(slug, voice, tone)
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    false
  end

  def self.payload(slug, voice, tone)
    "#{slug}/#{voice}/#{tone}"
  end

  def self.verifier
    Rails.application.message_verifier(:greeting_audio)
  end
end
