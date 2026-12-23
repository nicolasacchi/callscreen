# Picks the voice used for every audio segment of a call's lifetime (greeting +
# goodbye + voicemail prompt) and caches it on Call#selected_voice, so the
# rotation cursor advances at most once per call no matter how many segments
# fire. Extracted from TelnyxController#pick_voice_for_call! (ARCH-2) to make
# the selection ladder independently testable.
#
# Order: voice rotation list (voices of the caller's language) → cloned voice
# (_t<id>) → tenant default voice.
class VoiceSelector
  def self.for_call!(call)
    new(call).pick!
  end

  def initialize(call)
    @call = call
  end

  def pick!
    return @call.selected_voice if @call.selected_voice.present?

    tenant = @call.tenant
    voice =
      if repeat_spam_caller?
        # Screened again because they are below the auto-blacklist threshold,
        # but not someone to hand a sample of the operator's own voice to.
        tenant.greeting_voice
      elsif tenant.voice_rotation_ready?
        return tenant.next_rotated_voice!(@call)
      elsif tenant.voice_clone_ready?
        tenant.cloned_voice_dir
      else
        tenant.greeting_voice
      end

    @call.update_columns(selected_voice: voice) if voice.present?
    voice
  end

  private

  def repeat_spam_caller?
    @call.contact&.recent_spam_count(within: 30.days).to_i.positive?
  end
end
