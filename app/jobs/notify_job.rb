class NotifyJob < ApplicationJob
  include NotifiableClaim  # atomic notified_at claim + release-on-failure

  # Own queue so a long ScreeningJob (Whisper+LLM, up to ~2 min) holding the
  # single :default thread never delays another call's push. :default stays
  # 1-thread for SQLite claim-write contention (0736bea) — see config/queue.yml.
  queue_as :notifications
  # Absorbs the race where a Call is destroyed (e.g. by e2e teardown,
  # or operator manual delete) between ScreeningJob's enqueue and our
  # perform. Without this the job retries until the dead set, polluting
  # SolidQueue with no value.
  discard_on ActiveRecord::RecordNotFound

  # A push that the ntfy server rejected (or a transport error) is released and
  # retried with backoff rather than lost forever — a misconfigured topic or a
  # transient 5xx then self-heals instead of silently dropping every call.
  retry_on NtfyNotifier::DeliveryError, wait: :polynomially_longer, attempts: 5 do |job, error|
    Rails.logger.error("NotifyJob gave up after retries: #{error.message}")
    Sentry.capture_exception(error) if defined?(Sentry)
  end

  def perform(call_id)
    call = Call.find(call_id)
    # Atomic claim: exactly one concurrent claimant for this call wins, so a
    # call can't be pushed twice (e.g. apply_spam_response enqueues one and a
    # later ScreeningJob#finalize enqueues another, racing across the :default
    # and :notifications workers). notified_at is the claim token.
    #
    # NtfyNotifier returns false only on a real send failure (non-2xx / raised
    # transport error); a suppressed "disabled" tenant returns true. On failure,
    # push_notification_once releases the claim and we raise so retry_on
    # re-attempts — a rare double-send is far better than a permanently lost
    # notification.
    unless push_notification_once(call) { send_notification(call) }
      raise NtfyNotifier::DeliveryError, "ntfy push failed for call #{call.id}"
    end
  end

  private

  def send_notification(call)
    text = CallPushText.new(call)

    if text.only_too_frequent?
      push(text, text.withheld? ? :missed : :keeps_calling, too_frequent_lines(text), priority: "low")
    elsif call.spam?
      push(text, :spam, spam_lines(text), priority: "low")
    elsif call.unknown? && (text.known_caller? || !text.screened? || call.recording_url.blank?)
      # Nobody spoke to them and they left nothing. A stranger the assistant was
      # still questioning is the least urgent kind.
      priority = text.known_caller? || !text.screened? ? "default" : "low"
      push(text, :missed, missed_lines(text), priority: priority)
    elsif call.unknown?
      push(text, :silent, text.caller_lines << text.t(:said_nothing), priority: "default")
    elsif recording_lost?(call)
      push(text, :recording_lost, text.caller_lines << text.t(:recording_lost_line), priority: "high")
    elsif text.known_caller? || call.completed? || call.voicemail?
      push(text, :left_message, message_lines(text), priority: "high")
    elsif call.uncertain?
      # Must not look like a clean, high-priority call.
      push(text, :uncertain, uncertain_lines(text), priority: "default")
    else
      unless call.legit?
        Rails.logger.warn("NotifyJob: unexpected status #{call.status.inspect} for call #{call.id}")
        Sentry.capture_message("NotifyJob unexpected status #{call.status}") if defined?(Sentry)
      end
      push(text, :spoke, spoke_lines(text), priority: "high")
    end
  end

  # `priority` is what the call deserves on its own.
  def push(text, title, lines, priority:)
    call = text.call
    # The words of an earlier call are news of their own, however often the
    # caller had tried by then.
    repeated = RepeatedCalls.for(call) unless call.late_transcript?
    lines = [ text.late_transcript_line, (text.repeated_line(repeated) if repeated), *lines ]
    seconds = call.duration_seconds.to_i
    title = :left_message_with_duration if title == :left_message && seconds.positive?
    NtfyNotifier.notify(
      title: text.t(title, caller: text.caller_name, seconds: seconds), message: lines.compact.join("\n").strip,
      priority: priority_now(text, repeated, priority),
      url: call.tenant.ntfy_url, tenant_priority: call.tenant.ntfy_priority, call: call
    )
  end

  # ntfy makes a sound from "default" up; "low" shows the push without one
  # ("min" would also hide it among the other notifications).
  def priority_now(text, repeated, priority)
    call = text.call
    quiet = call.tenant.current_call_mode == "quiet"
    # However unsure the verdict: by day an insistent caller may still be heard.
    # Not a verdict: rejected for calling too often, or a report about somebody
    # the owner knows.
    suspect = ClassifierFeedback.spam_verdict?(call) || (call.spam_global? && !text.known_caller?)
    return "low" if quiet && suspect
    if repeated
      return "high" if repeated.loud?
      # The owner has just heard about this caller, unless only now they said
      # what they want.
      return repeated.first_message? ? priority : "low"
    end
    return priority unless quiet
    # The first push about a late transcript has already made its sound.
    text.chosen_caller? && !call.late_transcript? ? priority : "low"
  end

  def spam_lines(text)
    call  = text.call
    lines = text.caller_lines(identity: false) + spoken_lines(text)
    lines << text.t(:auto_blocked, button: text.t("buttons.not_spam")) if text.auto_blocked?
    return lines if text.known_caller?
    return lines << text.t(:too_frequent) unless call.verdict?
    verdict = [
      (text.t(:reason, reason: call.ai_reason) if call.ai_reason),
      (text.t(:confidence, percent: call.confidence_pct) if call.confidence_pct)
    ].compact
    verdict.any? ? lines.push("", *verdict) : lines
  end

  def too_frequent_lines(text)
    lines = text.caller_lines
    lines << text.t(text.withheld? ? :too_many_withheld : :too_frequent)
    lines << text.global_spam_line unless text.known_caller?
    lines
  end

  def missed_lines(text)
    lines = text.caller_lines
    lines << text.open_mode_line
    if text.rang_unanswered?
      lines.push(text.t(:nobody_answered), text.t(:no_message))
    elsif text.known_caller? || !text.screened?
      lines << text.t(:no_message)
    else
      lines << text.t(:hung_up_screening)
    end
  end

  def message_lines(text)
    lines = text.caller_lines
    lines << text.open_mode_line
    lines << text.t(:nobody_answered) if text.rang_unanswered?
    spoken = spoken_lines(text)
    lines.concat(spoken.presence || [ text.t(:no_transcript) ])
    lines << text.global_spam_line unless text.known_caller?
    lines
  end

  # A voicemail is "completed" as soon as Telnyx says it saved one; the audio may
  # still turn out to be out of reach.
  def recording_lost?(call)
    call.failed? || (call.completed? && transcript(call).nil? && call.recording_local_path.blank?)
  end

  def uncertain_lines(text)
    call  = text.call
    lines = text.caller_lines + spoken_lines(text) + [ "" ]
    # Without a verdict (classifier unreachable, unusable answer) there is no
    # suspicion about the caller to report.
    if call.ai_classification&.dig("error")
      lines << text.t(:classifier_unavailable)
    else
      lines << text.t(:unsure)
      lines << text.t(:reason, reason: call.ai_reason) if call.ai_reason
      lines << text.t(:confidence, percent: call.confidence_pct) if call.confidence_pct
    end
    lines << text.global_spam_line
  end

  def spoke_lines(text)
    lines = text.caller_lines + spoken_lines(text) + [ "" ]
    lines << text.verdict_line
    # A call the AI cleared although the shared spam list has the number is the
    # case a single-call verdict cannot see.
    lines << text.global_spam_line
  end

  # The one-line summary, then the caller's own words.
  def spoken_lines(text)
    words = transcript(text.call)
    [ text.call.ai_summary, (text.quote(words) if words) ].compact
  end

  def transcript(call)
    call.screening_transcript.presence || call.voicemail_transcript.presence
  end
end
