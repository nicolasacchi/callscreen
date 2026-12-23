# Runs after the screening recording is saved by Telnyx. Downloads the
# audio, transcribes with Whisper, classifies the transcript, and decides
# the call's final disposition. The recording IS the voicemail — there's
# no separate voicemail prompt after screening.
class ScreeningJob < ApplicationJob
  include RetryableTransport  # provides RETRYABLE (shared transient transport errors)

  queue_as :default
  discard_on ActiveRecord::RecordNotFound

  # When retries are exhausted, surface the failure to the operator (Sentry +
  # an ntfy alert) and mark the call :failed — otherwise a real caller's
  # screening could fail silently with no signal.
  retry_on(*RETRYABLE, wait: :polynomially_longer, attempts: 4) do |job, error|
    report_terminal_failure(job.arguments.first, error)
  end

  def self.report_terminal_failure(call_id, error)
    Rails.logger.error("ScreeningJob giving up on call #{call_id}: #{error.class}: #{error.message}")
    Sentry.capture_exception(error) if defined?(Sentry)
    call = Call.find_by(id: call_id)
    return unless call

    if call.recording_url.present?
      # We have the voicemail audio — only transcription/classification failed
      # (e.g. a sustained Whisper outage). Degrade gracefully to a voicemail the
      # operator can still act on, rather than a dead :failed with no recourse
      # (P2-5). The operator listens via the authenticated recording playback.
      call.update!(status: :voicemail) unless call.status == "voicemail"
    else
      call.update!(status: :failed)
    end
    NotifyJob.perform_later(call.id)
  end

  def perform(call_id)
    call = Call.find(call_id)
    # Only a call still waiting for its verdict. The reconcile watchdog can
    # queue a second job for the same call while the first is retrying; the
    # late one must not redo the work, nor overwrite a status set since —
    # by the first job or by the operator's "Mark spam". It does make sure the
    # push goes out: the job that saved the verdict may have been stopped
    # before it queued one (NotifyJob's claim keeps it to a single push).
    unless call.screening?
      NotifyJob.perform_later(call.id) if call.notified_at.nil?
      return
    end

    tenant = call.tenant

    local_path = RecordingDownloader.fetch(call)
    heard = WhisperClient.transcribe_call(call, local_path)
    transcript = heard.text

    call.update!(
      recording_local_path: local_path,
      screening_transcript: transcript,
      voicemail_transcript: transcript,
      detected_language: heard.language
    )

    if transcript.blank?
      finalize(call, status: :unknown)
      return
    end

    # Keyword-block rules short-circuit the LLM.
    keyword_rule = tenant.rules.active.keyword.action_block.find { |r| r.matches_transcript?(transcript) }
    if keyword_rule
      keyword_rule.increment!(:hit_count)
      classification = {
        "classification" => "spam",
        "confidence" => 1.0,
        "reason" => "Keyword rule: #{keyword_rule.value}"
      }
      finalize(call, status: :spam, ai_classification: classification, source: "keyword")
      return
    end

    result = CallClassification.for(call, transcript)

    case result["classification"]
    when "spam"
      if result["confidence"].to_f >= CallClassification.sensitivity(tenant)
        finalize(call, status: :spam, ai_classification: result, source: "llm")
      else
        finalize(call, status: :uncertain, ai_classification: result, source: "llm")
      end
    when "legit"
      # NB: an AI-legit verdict is deliberately NOT propagated to railsdav as an
      # allow contact. Central allow requires an explicit operator action
      # (ContactPolicySetter); auto-allowing on one smooth LLM verdict would be
      # a cross-tenant trust-poisoning vector.
      finalize(call, status: :legit, ai_classification: result, source: "llm")
    else
      finalize(call, status: :uncertain, ai_classification: result, source: "llm")
    end
  rescue *RETRYABLE
    # Defer to retry_on: re-raise so the backoff/exhaustion handler runs.
    # Do NOT mark :failed per-attempt (a later attempt may succeed).
    raise
  rescue => e
    # Non-retryable / unexpected error → terminal now. Surface it.
    self.class.report_terminal_failure(call_id, e)
    raise
  end

  private

  # Update only the classification fields. The controller owns flow_state
  # and the leg lifecycle (it sends the goodbye + hangup the moment the
  # recording arrives, so by the time this job finishes the leg is
  # usually already closed). Touching flow_state here would race with
  # handle_playback_or_speak_ended.
  def finalize(call, status:, ai_classification: nil, source: nil)
    attrs = { status: status }
    if source == "llm"
      attrs.merge!(CallClassification.attributes(ai_classification))
    elsif ai_classification
      attrs.merge!(ai_classification: ai_classification, ai_classification_source: source, moonshot_cost_usd: 0.0)
    end
    call.update!(attrs)
    # Before the push, which tells the owner about the block.
    auto_blacklist_if_pattern_match(call) if status == :spam
    NotifyJob.perform_later(call.id)
  end

  def auto_blacklist_if_pattern_match(call)
    decision = AutoBlacklistPolicy.decide(call)
    return unless decision.blacklist?

    contact = call.contact
    ContactPolicySetter.call(tenant: call.tenant, phone: contact.phone, policy: "block", source: "auto_blacklist")
    AuditLog.record(
      action: "auto_blacklist", subject: contact, tenant: call.tenant,
      from: call.from_number, spam_count: decision.count,
      window_days: decision.window_days, threshold: decision.threshold
    )
  rescue StandardError => e
    # The verdict is saved: the owner must still hear of it as spam.
    Rails.logger.error("auto-blacklist failed for call #{call.id}: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
  end
end
