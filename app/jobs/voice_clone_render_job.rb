# Renders a tenant's full greeting catalog using Chatterbox cloned from
# their uploaded voice sample. Two modes:
#
#  - In-container: production image ships /opt/tts_venv with Chatterbox.
#    The job invokes scripts/clone_render.py inside the container via
#    SolidQueue. Tenant.voice_clone_rendered_at is set on success.
#  - Host-driven (legacy fallback): if the venv isn't present (e.g. an
#    older image), the job logs an instruction and the operator runs
#    `bin/clone_render <id>` on the host. Same shared storage volume.
#
# Either way, on success the tenant.voice_clone_rendered_at gets set.
class VoiceCloneRenderJob < ApplicationJob
  include TimedSubprocess

  # :rendering, not :default — a clone render can run for 15 minutes, and
  # :default is the single thread that classifies live calls.
  queue_as :rendering
  discard_on ActiveRecord::RecordNotFound

  # A cloned render is a best-effort fallback voice; retry transient blips but
  # surface terminal failure (Sentry) so the operator isn't silently left on
  # the default voice with voice_clone_rendered_at stuck nil.
  retry_on StandardError, attempts: 3, wait: :polynomially_longer do |job, error|
    Rails.logger.error("VoiceCloneRenderJob giving up tenant #{job.arguments.first}: #{error.class}: #{error.message}")
    Sentry.capture_exception(error) if defined?(Sentry)
  end

  # A render that hit the time limit will hit it again; retrying only holds
  # the queue for another 15 minutes.
  discard_on TimedSubprocess::TimeoutError do |job, error|
    Rails.logger.error("VoiceCloneRenderJob timed out for tenant #{job.arguments.first}: #{error.message}")
    Sentry.capture_exception(error) if defined?(Sentry)
  end

  CLONE_TIMEOUT_SECS = 900

  def perform(tenant_id)
    tenant = Tenant.find(tenant_id)
    return if tenant.voice_sample_path.blank?
    # No consent on record, no clone: the sample may have been uploaded
    # without ticking the consent box.
    return if tenant.voice_clone_consent_at.blank?

    sample_abs = StoragePaths::VOICE_SAMPLES.join(tenant.voice_sample_path).to_s
    unless File.exist?(sample_abs)
      Rails.logger.warn("VoiceCloneRenderJob: sample missing for tenant #{tenant_id}: #{sample_abs}")
      return
    end

    if in_container_render_available?
      run_in_container(tenant, sample_abs)
    else
      Rails.logger.info(
        "VoiceCloneRenderJob: TTS venv not found (#{tts_python.inspect}). " \
        "Run `bin/clone_render #{tenant.id}` on the host instead."
      )
    end
  end

  private

  def in_container_render_available?
    return false if Rails.env.test?
    File.executable?(tts_python.to_s)
  rescue StandardError
    false
  end

  # In production the venv lives at /opt/tts_venv (built by the
  # Dockerfile's tts_build stage). Override via TTS_VENV_PYTHON for
  # other deployments. Local dev fallback is .venv at the repo root.
  def tts_python
    return ENV["TTS_VENV_PYTHON"] if ENV["TTS_VENV_PYTHON"].present?
    candidates = [ "/opt/tts_venv/bin/python", Rails.root.join(".venv", "bin", "python").to_s ]
    candidates.find { |p| File.executable?(p) }
  end

  def run_in_container(tenant, sample_abs)
    script = Rails.root.join("scripts", "clone_render.py").to_s
    # --from-db reads phrases from the SQLite phrases table (DB-backed
    # since the per-contact phrase rewrite). Without this flag the
    # script would regex-parse greeting_catalog.rb, missing every
    # user-authored phrase the tenant has added.
    cmd = [ tts_python, script, tenant.id.to_s, "--sample", sample_abs, "--from-db" ]

    Rails.logger.info("VoiceCloneRenderJob: running #{cmd.join(' ')}")
    output = run_timed(cmd, timeout: CLONE_TIMEOUT_SECS, label: "clone_render")
    if output.to_s.include?("RENDERED #{tenant.id}")
      # update_column: an unrelated validation error on the tenant must not
      # fail (and re-run) a render that just succeeded.
      tenant.update_column(:voice_clone_rendered_at, Time.current)
      Rails.logger.info("VoiceCloneRenderJob: rendered tenant #{tenant.id}")
    else
      raise "clone_render produced no success marker: #{output.to_s.last(2_000)}"
    end
  end
end
