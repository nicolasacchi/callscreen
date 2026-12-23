# Turns operator corrections into classifier inputs (P2-2 learning loop), so the
# system stops re-classifying the same caller from scratch every time.
#
#   examples:     up to MAX_EXAMPLES recent calls this tenant's operator manually
#                 labeled (mark_spam / mark_legit), as few-shot exemplars.
#   contact_hint: a one-line summary of how this caller has been classified
#                 before, appended to the system prompt.
#
# Read-only and bounded; safe to call on the screening hot-ish path (it runs in
# the async ScreeningJob, not the webhook).
class ClassifierFeedback
  MAX_EXAMPLES = 5
  SCAN_LIMIT   = 60

  Result = Struct.new(:examples, :contact_hint, keyword_init: true)

  def self.for(tenant:, contact:)
    new(tenant: tenant, contact: contact).build
  end

  # Every operator action that says what a call was — the ntfy buttons
  # (whitelist / block / report) as much as the console's mark buttons.
  CORRECTIONS = {
    "mark_spam" => "spam", "block_number" => "spam", "report_spam_globally" => "spam",
    "mark_legit" => "legit", "whitelist_number" => "legit"
  }.freeze

  # A call over the burst limit is stored as spam, but nobody judged the caller:
  # somebody redialling in an emergency must not become more suspicious by it.
  BURST_LIMIT_SOURCE = "rate_limit"

  def self.spam_verdict?(call)
    call.spam? && call.ai_classification_source != BURST_LIMIT_SOURCE
  end

  # The same for a relation. IS NOT, unlike <>, keeps the calls without a source.
  def self.spam_verdicts(calls)
    calls.where(status: :spam).where("calls.ai_classification_source IS NOT ?", BURST_LIMIT_SOURCE)
  end

  def initialize(tenant:, contact:)
    @tenant  = tenant
    @contact = contact
  end

  def build
    Result.new(examples: examples, contact_hint: contact_hint)
  end

  private

  # The counts include the classifier's own earlier verdicts, so the wording
  # must not present them as the operator's confirmation.
  def contact_hint
    return nil unless @contact
    # A withheld number is one contact shared by unrelated callers.
    return nil unless PhoneNumberNormalizer.e164(@contact.phone)
    spam  = self.class.spam_verdicts(@contact.calls).count
    legit = @contact.calls.where(status: :legit).count
    return nil if spam.zero? && legit.zero?
    "Earlier verdicts for this number (#{@contact.phone}), by the AI or the operator: spam #{spam}×, legit #{legit}×."
  end

  # Recent operator-corrected calls with a usable transcript, de-duplicated by
  # call. Bounded scan; capped at MAX_EXAMPLES.
  def examples
    logs = AuditLog.where(tenant_id: @tenant.id, subject_type: "Call", action: CORRECTIONS.keys)
                   .recent.limit(SCAN_LIMIT)

    # One query for every transcript, instead of a full Call row per audit line.
    transcripts = Call.where(id: logs.map(&:subject_id).uniq).pluck(:id, :screening_transcript).to_h

    seen = {}
    out  = []
    logs.each do |log|
      break if out.size >= MAX_EXAMPLES
      next if seen[log.subject_id]
      seen[log.subject_id] = true
      transcript = transcripts[log.subject_id]
      next if transcript.blank?
      out << { transcript: transcript, label: CORRECTIONS.fetch(log.action) }
    end
    out
  end
end
