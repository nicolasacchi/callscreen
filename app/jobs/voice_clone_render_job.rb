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
#
# In the container the script writes to a staging directory: each file is checked
# before it goes into use, and only those that did not pass are rendered again.
class VoiceCloneRenderJob < ApplicationJob
  include TimedSubprocess
  include KeepsAcceptedAudio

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

  # Limit for all runs of the script together; the checks come on top.
  CLONE_TIMEOUT_SECS = 900

  ClonedGreeting = Struct.new(:phrase, :language, :tone, :path, :selection, keyword_init: true) do
    # As clone_render.py names it.
    def key
      "#{phrase.slug}/#{tone}"
    end

    # No longer true once somebody edits or deletes the phrase.
    def current?
      Phrase.exists?(id: phrase.id, "text_#{language}": phrase.text(language))
    end
  end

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
    staging = GreetingsStorage::ROOT.join(".clone_t#{tenant.id}")
    FileUtils.rm_rf(staging)
    greetings = cloned_greetings(tenant)
    @seconds_left = CLONE_TIMEOUT_SECS

    pending = greetings.reject { |greeting| accepted_before?(greeting.path, spoken(tenant, greeting)) }
    only = pending if pending.size < greetings.size
    failure = render_take(tenant, sample_abs, staging, only: only) unless only&.empty?
    pending = put_good_ones_in_use(tenant, staging, pending)
    (GreetingSelection::MAX_TAKES - 1).times do
      break if failure || pending.empty? || !@seconds_left.positive?
      stopped = render_take(tenant, sample_abs, staging, only: pending)
      pending = put_good_ones_in_use(tenant, staging, pending)
      break if stopped
    end

    pending.each do |greeting|
      next unless greeting.selection.doubtful? && wanted?(tenant, greeting)
      greeting.selection.settle(keep_previous: previous_usable?(tenant, greeting))
    end
    record_warnings(tenant, greetings)
    raise failure if failure

    # Directly in the database: an unrelated validation error on the tenant must
    # not fail (and re-run) a render that just succeeded.
    if same_sample(tenant).update_all(voice_clone_rendered_at: Time.current).positive?
      Rails.logger.info("VoiceCloneRenderJob: rendered tenant #{tenant.id}")
    end
  ensure
    FileUtils.rm_rf(staging) if staging
    greetings&.each { |greeting| greeting.selection.discard }
  end

  # The files clone_render.py --from-db makes. As there, the later of two phrases
  # with one slug wins.
  def cloned_greetings(tenant)
    Phrase.visible_to(tenant).order(:id).index_by(&:slug).values.flat_map do |phrase|
      languages = %w[it en].select { |language| phrase.public_send("text_#{language}").present? }
      languages.product(GreetingCatalog::TONE_SLUGS).map do |language, tone|
        tone = "#{tone}_en" if language == "en"
        path = GreetingsStorage.path_for(phrase.slug, tenant.cloned_voice_dir, tone)
        selection = GreetingSelection.new(path, text: phrase.text(language), language: language)
        ClonedGreeting.new(phrase: phrase, language: language, tone: tone, path: path, selection: selection)
      end
    end
  end

  # Returns the error, if any: the files finished before it are still good.
  def render_take(tenant, sample_abs, staging, only: nil)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    synthesize(tenant, sample_abs, staging, only: only, timeout: @seconds_left)
    nil
  rescue StandardError => e
    Rails.logger.warn("VoiceCloneRenderJob: tenant #{tenant.id}: #{e.message}")
    e
  ensure
    @seconds_left -= Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  # Returns the greetings that still have no good file.
  def put_good_ones_in_use(tenant, staging, greetings)
    greetings.reject do |greeting|
      staged = staging.join("#{greeting.key}.wav")
      next false unless staged.exist?
      next true unless wanted?(tenant, greeting)
      greeting.selection.offer(staged) && remember_accepted(greeting.path, spoken(tenant, greeting))
    end
  end

  # The text, in the voice of this sample: each upload records a new consent.
  def spoken(tenant, greeting)
    "#{tenant.voice_clone_consent_at.iso8601(6)} #{greeting.phrase.text(greeting.language)}"
  end

  def wanted?(tenant, greeting)
    greeting.current? && same_sample(tenant).exists?
  end

  # The tenant, unless the sample was replaced or removed since the job started.
  def same_sample(tenant)
    Tenant.where(id: tenant.id, voice_sample_path: tenant.voice_sample_path,
                 voice_clone_consent_at: tenant.voice_clone_consent_at)
  end

  # Whether the file in use has the voice of this sample and says this text. A
  # tenant's own phrase loses its cloned audio when its text changes; a shared one
  # does not, so listen to it.
  def previous_usable?(tenant, greeting)
    return false if tenant.voice_clone_rendered_at.nil?
    return true if greeting.phrase.tenant_id

    greeting.path.exist? &&
      GreetingCheck.call(greeting.path, greeting.phrase.text(greeting.language), language: greeting.language).status == :ok
  end

  def record_warnings(tenant, greetings)
    greetings.group_by(&:phrase).each do |phrase, versions|
      message = Phrase.where(id: phrase.id).pick(:last_render_error)
      # A render that failed matters more.
      next if message.present? && !GreetingWarning.warning?(message)

      name = ->(greeting) { "#{tenant.cloned_voice_dir}/#{greeting.tone}" }
      files = GreetingWarning.files(message) - versions.select { |v| v.selection.accepted? }.map(&name)
      files |= versions.select { |v| v.selection.doubtful? }.map(&name)
      warning = GreetingWarning.message(files)
      next if warning == message
      Phrase.where(id: phrase.id).update_all(last_render_error: warning, updated_at: Time.current)
    end
  end

  def synthesize(tenant, sample_abs, staging, only:, timeout:)
    script = Rails.root.join("scripts", "clone_render.py").to_s
    # --from-db reads phrases from the SQLite phrases table (DB-backed
    # since the per-contact phrase rewrite). Without this flag the
    # script would regex-parse greeting_catalog.rb, missing every
    # user-authored phrase the tenant has added.
    cmd = [ tts_python, script, tenant.id.to_s, "--sample", sample_abs, "--from-db",
            "--out-dir", staging.to_s, "--seed", GreetingSelection.new_seed.to_s ]
    cmd.push("--only", only.map(&:key).join(",")) if only

    Rails.logger.info("VoiceCloneRenderJob: running #{cmd.join(' ')}")
    output = run_timed(cmd, timeout: timeout, label: "clone_render")
    return if output.include?("RENDERED #{tenant.id}")
    raise "clone_render produced no success marker: #{output.last(2_000)}"
  end
end
