# Renders a single Phrase across the tenant's active voice set × tones.
# Runs on the dedicated `:rendering` queue so a bulk render storm doesn't
# block ScreeningJob / NotifyJob on the `:default` queue.
#
# Triggers:
#   - Phrase after_save when text_it/text_en changes
#   - Tenant adds a voice (rotation list / cloned voice activation)
#   - Admin "Render now" button
#
# When `voice:` is given, render only that voice; otherwise iterate the
# tenant's active voice set. For shared phrases (tenant_id: nil) the
# active voice set is the union across every tenant.
#
# A phrase that is already "rendered" keeps that status while it is rendered
# again and if that fails (the error goes to last_render_error): its audio is
# still valid, and the resolver would otherwise drop the phrase from every pool.
# A text change resets the status to "pending" (Phrase), so a phrase whose audio
# says something else is never treated this way.
#
# Chatterbox files are checked before they go into use (GreetingSelection). A
# phrase whose files never pass stays usable, with a GreetingWarning.
require "open3"

class PhraseRenderJob < ApplicationJob
  include TimedSubprocess
  include KeepsAcceptedAudio

  queue_as :rendering
  discard_on ActiveRecord::RecordNotFound

  # On final exhaustion, surface the failure (Sentry) and record it on the
  # phrase so a tenant's silently-broken greeting render leaves an operator
  # signal beyond the per-attempt log line. Mirrors the VoiceCloneRenderJob
  # exhaustion handler.
  retry_on StandardError, attempts: 3, wait: :polynomially_longer do |job, error|
    phrase_id = job.arguments.first
    Rails.logger.error("PhraseRenderJob giving up phrase #{phrase_id}: #{error.class}: #{error.message}")
    Sentry.capture_exception(error) if defined?(Sentry)
    record_failure(phrase_id, error)
  end

  def self.record_failure(phrase_id, error)
    phrase = Phrase.where(id: phrase_id)
    # updated_at: OperatorHealthWatchdogJob counts the failures of the last hour.
    failure = { last_render_error: "#{error.class}: #{error.message.to_s.first(500)}", updated_at: Time.current }
    phrase.where.not(render_status: "rendered").update_all(render_status: "failed", **failure)
    phrase.where(render_status: "rendered").update_all(failure)
  end

  TONES = %w[natural slow].freeze
  RENDER_TIMEOUT_SECS = 180

  def perform(phrase_id, voice: nil)
    phrase = Phrase.find(phrase_id)
    voices = voice ? [ voice.to_s ] : voices_for(phrase)
    return defer_until_a_voice_exists(phrase) if voices.empty?

    # The cloned files are not rendered here, so what is known of them stays.
    @doubtful = GreetingWarning.files(phrase.last_render_error).select { |file| file.start_with?("_t") }
    @audio_says_text = phrase.render_status == "rendered"
    unless @audio_says_text
      phrase.update!(render_status: "rendering", last_render_error: nil)
      remove_audio_of_other_voices(phrase, voices) if voice.nil?
    end

    voices.each do |v|
      TONES.each do |tone|
        # A sign of life for RequeueStuckRendersJob: checks and new attempts can
        # make the whole render longer than its limit.
        Phrase.where(id: phrase.id, render_status: "rendering").update_all(updated_at: Time.current)
        render_one!(phrase, v, tone)
      end
    end

    # Only if the text is still the one just rendered: an edit made meanwhile
    # has reset the status and queued its own job, which must not find the
    # phrase "rendered" with the old words.
    now = Time.current
    Phrase.where(id: phrase.id, text_it: phrase.text_it, text_en: phrase.text_en)
          .update_all(render_status: "rendered", last_rendered_at: now,
                      last_render_error: GreetingWarning.message(@doubtful), updated_at: now)
  rescue StandardError => e
    self.class.record_failure(phrase_id, e)
    raise
  end

  private

  def voices_for(phrase)
    tenants = phrase.tenant_id ? [ phrase.tenant ] : Tenant.all.to_a
    tenants.flat_map { |t| active_voices_for(t) }.uniq
  end

  def active_voices_for(tenant)
    set = []
    set << tenant.greeting_voice if tenant.greeting_voice.present?
    set.concat(tenant.voice_rotation_voice_list)
    # Cloned voices (prefix `_t<id>`) intentionally excluded: their
    # render path uses ChatterboxMultilingualTTS + audio_prompt + the
    # language-suffix tone scheme (`<tone>_en.wav`), which lives in
    # clone_render.py + VoiceCloneRenderJob. Cloned audio for a newly
    # authored phrase appears when the tenant re-runs voice clone.
    configured = set.compact.uniq.reject { |v| v.blank? || v.to_s.start_with?("_t") }
    # Playback swaps the voice by caller language (im_nicola → am_michael for
    # an English caller), so render the counterpart too — and only voices the
    # TTS can produce (the Telnyx built-ins alice/man/woman are not files).
    configured.flat_map { |v| %w[it en].map { |lang| GreetingCatalog.voice_for_language(v, lang) } }
              .uniq & GreetingCatalog::VOICE_SLUGS
  end

  # Files left by voices no longer in use may say the previous text. If such a
  # voice comes back, the phrase stays selectable while it is rendered again, so
  # they would be played. Without a file the caller hears the current text from
  # Telnyx. A shared phrase gets here when a migration changes its text. The
  # cloned voice is not touched here: this also runs when the text is unchanged,
  # and nothing would render the clone again (Phrase removes it when the text
  # changes).
  def remove_audio_of_other_voices(phrase, voices)
    return if Phrase.where(slug: phrase.slug).where.not(id: phrase.id).exists?
    (GreetingCatalog::VOICE_SLUGS - voices).each do |voice|
      FileUtils.rm_rf(GreetingsStorage.path_for(phrase.slug, voice, TONES.first).dirname)
    end
  end

  def render_one!(phrase, voice, tone)
    out_path = GreetingsStorage.path_for(phrase.slug, voice, tone)
    FileUtils.mkdir_p(File.dirname(out_path))

    # Written aside and renamed: the phrase may be playing on a call right now.
    partial = out_path.sub_ext(".part.wav")
    if GreetingCatalog.chatterbox_voice?(voice)
      render_checked!(phrase, voice, tone, out_path, partial)
    else
      synthesize(phrase, voice, tone, partial)
      File.rename(partial, out_path)
    end
  ensure
    FileUtils.rm_f(partial) if partial
  end

  def render_checked!(phrase, voice, tone, out_path, partial)
    language = GreetingCatalog.language_of(voice)
    text = phrase.text(language)
    language = text == phrase.text_it ? "it" : "en"
    return if accepted_before?(out_path, text)

    selection = GreetingSelection.new(out_path, text: text, language: language)

    GreetingSelection::MAX_TAKES.times do |take|
      begin
        synthesize(phrase, voice, tone, partial, seed: GreetingSelection.new_seed)
      rescue StandardError => e
        # Raising would render every voice again; an earlier take can be used.
        raise if take.zero?
        Rails.logger.warn("PhraseRenderJob: phrase=#{phrase.id} voice=#{voice} tone=#{tone} no further take: #{e.message}")
        break
      end
      return remember_accepted(out_path, text) if selection.offer(partial)
    end

    selection.settle(keep_previous: @audio_says_text)
    @doubtful << "#{voice}/#{tone}"
  ensure
    selection&.discard
  end

  # Writes the audio to `out`. Another seed gives another reading of the text.
  def synthesize(phrase, voice, tone, out, seed: nil)
    # No TTS in tests.
    return FileUtils.touch(out) if Rails.env.test?

    cmd = [ tts_python, script_path,
            "--slug",    phrase.slug,
            "--text-it", phrase.text_it.to_s,
            "--text-en", phrase.text_en.to_s,
            "--voice",   voice,
            "--tone",    tone,
            "--out",     out.to_s ]
    cmd.push("--seed", seed.to_s) if seed

    Rails.logger.info("PhraseRenderJob: phrase=#{phrase.id} voice=#{voice} tone=#{tone}")
    run_timed(cmd, timeout: RENDER_TIMEOUT_SECS, label: "render_phrase")
  end

  def defer_until_a_voice_exists(phrase)
    # No active voices = nothing to render right now; the trigger that adds a
    # voice will re-enqueue.
    phrase.update_columns(render_status: "pending") unless phrase.render_status == "rendered"
    Rails.logger.info("PhraseRenderJob: phrase=#{phrase.id} no active voices, deferred")
  end

  def script_path
    Rails.root.join("scripts", "render_phrase.py").to_s
  end

  def tts_python
    return ENV["TTS_VENV_PYTHON"] if ENV["TTS_VENV_PYTHON"].present?
    [ "/opt/tts_venv/bin/python", Rails.root.join(".venv", "bin", "python").to_s ]
      .find { |p| File.executable?(p) } || "python3"
  end
end
