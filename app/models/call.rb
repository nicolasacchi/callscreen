class Call < ApplicationRecord
  include CallFollowUp
  belongs_to :tenant
  belongs_to :contact, optional: true, counter_cache: true

  enum :status, {
    initiated: 0,
    screening: 1,
    spam: 2,
    legit: 3,
    uncertain: 4,
    recording: 5,
    completed: 6,
    failed: 7,
    unknown: 8,        # caller said nothing — no enough signal to classify
    voicemail: 9       # recording captured but transcription unavailable (P2-5 graceful degradation)
  }

  # Leg-lifecycle states assigned by the Voice API dispatcher (the flows are
  # described at the top of TelnyxController).
  # NB: "recording" here means a voicemail message is being recorded; the
  # `status` of the same name covers the whole voicemail flow.
  FLOW_STATES = %w[
    initiated
    answered
    screening_prompt_playing
    screening_recording
    voicemail_answering
    voicemail_prompt_playing
    recording
    transfer_dialing
    bridged
    hanging_up_after_speak
    spam_disclose_playing
    troll_playing
    done
  ].freeze

  serialize :ai_classification, coder: JSON
  # Snapshot of the railsdav contact-lookup result captured at call.initiated
  # (policy / addressbook / contact_id / spam_metadata). Lets the admin view and
  # ntfy push show the central reputation without a second lookup.
  serialize :external_lookup_meta, coder: JSON
  # What was decided at call.initiated and why: "disposition"
  # (ring/voicemail/screen/spam), "basis", "group", "mode", "ring_skip" (why the
  # phone was not rung), "ring" (ringing/answered/no_answer) and "ring_push"
  # ("failed" when the push that says who is calling did not go out).
  # "late_transcription_tries" is added after the call by LateTranscriptionJob.
  serialize :routing, coder: JSON

  validates :flow_state, inclusion: { in: FLOW_STATES }

  # Tells railsdav about the call's outcome (auto-capture of unknown callers,
  # family sharing). Callback-skipping writes (update_all) must report
  # explicitly — see TelnyxController#handle_recording_saved.
  after_commit :report_call_event, on: %i[create update], if: :saved_change_to_status?

  scope :today,        -> { where(created_at: Time.current.all_day) }
  scope :recent,       -> { order(created_at: :desc) }
  scope :unattributed, -> { where(unattributed: true) }

  def contact_name
    contact&.display_name || from_number
  end

  def ai_reason
    ai_classification&.dig("reason")
  end

  # The assistant, a list or a rule judged the caller. Reaching the burst limit is
  # no judgement, and neither is an assistant that gave no answer.
  def verdict?
    ai_classification.present? && !ai_classification["error"] &&
      ai_classification_source != ClassifierFeedback::BURST_LIMIT_SOURCE
  end

  # One-line operator-facing TL;DR of the voicemail (Italian), produced by the
  # classifier (P2-3). Nil for calls classified before this existed or by a
  # non-LLM source, or when the model answered with something else than text.
  def ai_summary
    s = ai_classification&.dig("summary")
    s.presence if s.is_a?(String)
  end

  def ai_confidence
    ai_classification&.dig("confidence")
  end

  # --- railsdav lookup snapshot accessors (external_lookup_meta) ---
  def external_policy      = external_lookup_meta&.dig("policy")
  def external_addressbook = external_lookup_meta&.dig("addressbook")
  def external_contact_id  = external_lookup_meta&.dig("contact_id")
  def spam_global_meta     = external_lookup_meta&.dig("spam_metadata") || {}
  # "own" / "family": whose address book matched. "caller" / "family" origin:
  # the matched contact was auto-created by railsdav ("caller" = unverified).
  def external_via           = external_lookup_meta&.dig("via")
  def external_origin        = external_lookup_meta&.dig("origin")
  def external_family_member = external_lookup_meta&.dig("family_member")
  def external_name          = external_lookup_meta&.dig("name")
  def external_contact_url   = external_lookup_meta&.dig("contact_url")
  def external_policy_source = external_lookup_meta&.dig("policy_source")
  def external_policy_group  = external_lookup_meta&.dig("policy_group")

  # In the operator's own address book, and not captured there by railsdav from
  # an unknown caller. Same rule as RailsdavContactsClient::Result#saved?.
  def saved_contact?
    external_contact_id.present? && external_via != "family" && external_origin != "caller"
  end

  # --- routing accessors ---
  def routing_disposition = routing&.dig("disposition")
  def routing_basis       = routing&.dig("basis")
  def ring_skip           = routing&.dig("ring_skip")
  def ring_result         = routing&.dig("ring")
  def ring_push_failed?   = routing&.dig("ring_push") == "failed"

  # --- transcription ---
  # How often LateTranscriptionJob has tried this call.
  def late_transcription_tries = routing&.dig("late_transcription_tries").to_i

  # The words arrived later than the first push, because Whisper was down.
  def late_transcript?
    late_transcription_tries.positive? && (screening_transcript.presence || voicemail_transcript).present?
  end

  # "francese": what the caller spoke, in the owner's words. nil when Whisper was
  # told the language, or when it is the owner's own.
  def spoken_language_name
    locale = tenant.admin_locale
    return if detected_language.blank? || detected_language == locale
    I18n.t(detected_language, scope: :languages, locale: locale, default: nil)
  end

  # A result means the phone was rung, also when the transfer command had looked
  # refused and the call was already on its way to voicemail.
  def routing_with_ring(result) = (routing || {}).merge("disposition" => "ring", "ring" => result)

  # The number is known only through a family member: either matched in their
  # book, or already copied from it into the operator's own (origin "family").
  # A copy nobody reviewed is no more "saved by the operator" than the match.
  def family_contact? = external_via == "family" || external_origin == "family"

  # A number the operator can trust or block: a real one. "anonymous" is one
  # shared contact — trusting it once would let every withheld caller through.
  def listable_number?
    PhoneNumberNormalizer.e164(from_number).present?
  end

  # The audio is gone: never stored locally (or removed by retention) and the
  # Telnyx link behind recording_url has long expired.
  def recording_expired?
    recording_local_path.blank? && created_at < Setting.recording_retention.ago
  end

  # The jobs gave up on the audio of a message, and the owner was told so. Until
  # that push a "completed" call may still be waiting for its download.
  def recording_lost?
    return false if recording_local_path.present?
    failed? || (completed? && notified_at.present? && [ screening_transcript, voicemail_transcript ].all?(&:blank?))
  end

  # What the caller said about themselves, as extracted by the classifier.
  # Untrusted: a claim, never an identity.
  def declared_caller_name = ai_classification&.dig("caller_name").presence
  def declared_caller_org  = ai_classification&.dig("caller_org").presence

  # One-line spam evidence forwarded to railsdav's shared spam DB as `notes`, so
  # a globally-reported number records WHY it was flagged (the LLM reason
  # callscreen already computed) instead of a bare number. nil when there's no
  # LLM evidence, so the reporter's blank-notes guard omits it. Control chars
  # stripped + length-capped before it crosses the API boundary.
  def spam_evidence_note
    body = ai_summary.presence || ai_reason.presence
    return nil if body.blank?
    note = body.to_s
    note += " (conf #{confidence_pct}%)" if confidence_pct
    note.gsub(/[\r\n\x00-\x1F\x7F]+/, " ").strip.first(500)
  end

  # AI confidence as a whole-number percentage, or nil when unknown. Single home
  # for the `(confidence * 100).round` idiom duplicated across NotifyJob /
  # TranscribeRecordingJob / the call views (CQ-5).
  def confidence_pct
    return nil if ai_confidence.nil?
    (ai_confidence.to_f * 100).round
  end

  def llm_classified?
    ai_classification_source == "llm"
  end

  def total_cost_usd
    (telnyx_cost_usd || 0).to_f + (moonshot_cost_usd || 0).to_f
  end

  # Per-row total-cost SQL expression (Telnyx + Moonshot, NULL-safe). Single
  # home for the formula the costs dashboard aggregates (CQ-9); mirrors
  # #total_cost_usd above.
  TOTAL_COST_SQL = "COALESCE(telnyx_cost_usd, 0) + COALESCE(moonshot_cost_usd, 0)".freeze

  def self.total_cost_sum_sql
    Arel.sql("SUM(#{TOTAL_COST_SQL})")
  end

  private

  # Best-effort: an after_commit that raises would surface in whoever wrote the
  # status (webhook dispatcher, ScreeningJob) after the write already committed.
  def report_call_event
    RailsdavCallEventJob.maybe_enqueue(self, was: saved_change_to_status&.first)
  rescue StandardError => e
    Rails.logger.warn("Call #{id}: railsdav call-event enqueue failed: #{e.class}: #{e.message}")
  end
end
