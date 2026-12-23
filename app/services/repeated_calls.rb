# Somebody who calls again within minutes because nobody answered: the one sign
# of urgency a caller can give without saying a word.
class RepeatedCalls
  WINDOW = 10.minutes
  # The counts at which the push makes itself heard. In between it stays silent,
  # so that a caller who dials ten times does not ring ten times.
  LOUD_COUNTS = [ 2, 4, 8 ].freeze
  # From here on a spam verdict is trusted: a call centre that redials is not urgent.
  SURE_SPAM_CONFIDENCE = 0.8
  # Fewer reports on the shared spam list can be one person's mistake.
  SEVERAL_REPORTS = 3
  # Calls rejected because the owner had blocked the number.
  BLOCK_SOURCES = %w[railsdav blacklist].freeze
  # The caller spoke to the assistant or left a recording.
  MESSAGE_STATUSES = %w[legit uncertain completed voicemail failed].freeze
  # A block is looked up as it stands today, since the owner may have lifted it.
  OWNER_VERDICTS = (ClassifierFeedback::CORRECTIONS.keys - %w[block_number]).freeze

  # count includes the call itself; minutes since the first of them.
  # first_message: the caller says something now and had not in the calls before.
  Result = Struct.new(:count, :minutes, :loud, :first_message, keyword_init: true) do
    def loud? = loud
    def first_message? = first_message
  end

  # nil for a single call, and for callers whose insistence means nothing.
  def self.for(call) = new(call).result

  # Rejected by the burst limit alone: nothing else speaks against the caller.
  def self.only_too_frequent?(call) = new(call).only_too_frequent?

  def initialize(call)
    @call = call
  end

  def only_too_frequent?
    over_burst_limit? && !spam_before?
  end

  def result
    # All withheld callers share one from_number.
    return unless @call.listable_number?
    return if answered?(@call) || (over_burst_limit? && spam_before?)

    earlier = before(@call)
    return if earlier.empty?
    return if [ *earlier, @call ].any? { |call| surely_spam?(call) } || known_spam?

    count = earlier.size + 1
    Result.new(
      count: count,
      minutes: ((@call.created_at - earlier.first.created_at) / 1.minute).round.clamp(1..),
      # Calling every nine minutes keeps the count at two: only the first call
      # to reach a count is loud.
      loud: LOUD_COUNTS.include?(count) && earlier.none? { |call| before(call).size + 1 >= count },
      first_message: message?(@call) && earlier.none? { |call| message?(call) }
    )
  end

  private

  # The unanswered calls in the window before this one, oldest first.
  def before(call)
    unanswered.select { |other| other.created_at < call.created_at && other.created_at >= call.created_at - WINDOW }
  end

  # Since the last conversation: once they have talked, the caller starts afresh.
  # Two windows long, because the calls in the first one have a count of their own.
  def unanswered
    @unanswered ||= @call.tenant.calls
                         .where(from_number: @call.from_number, created_at: (@call.created_at - 2 * WINDOW)...@call.created_at)
                         .order(created_at: :desc).take_while { |call| !answered?(call) }.reverse
  end

  def answered?(call) = call.ring_result == "answered"
  def message?(call)  = MESSAGE_STATUSES.include?(call.status)

  def over_burst_limit?
    @call.spam? && !ClassifierFeedback.spam_verdict?(@call)
  end

  # Any verdict counts here, sure or not, since the owner last cleared the number.
  def spam_before?
    return false unless @call.listable_number?
    return true if known_spam?

    verdicts = ClassifierFeedback.spam_verdicts(calls_of_number.where(created_at: ...@call.created_at))
                                 .where("calls.ai_classification_source IS NULL OR calls.ai_classification_source NOT IN (?)", BLOCK_SOURCES)
    verdicts = verdicts.where(created_at: owner_verdict.created_at..) if owner_verdict
    verdicts.exists?
  end

  # Rules, lists and blocks have a confidence of 1, or none.
  def surely_spam?(call)
    ClassifierFeedback.spam_verdict?(call) &&
      (call.ai_confidence.nil? || call.ai_confidence.to_f >= SURE_SPAM_CONFIDENCE)
  end

  def known_spam?
    return true if @call.contact&.blacklisted?
    return false if @call.contact&.whitelisted?
    widely_reported? || marked_as_spam?
  end

  # The shared list has no say about a contact the owner saved (see CallPolicy).
  def widely_reported?
    @call.spam_global? && !@call.saved_contact? && @call.spam_global_meta["report_count"].to_i >= SEVERAL_REPORTS
  end

  def marked_as_spam?
    owner_verdict.present? && ClassifierFeedback::CORRECTIONS.fetch(owner_verdict.action) == "spam"
  end

  # The owner's latest word on any call from this number.
  def owner_verdict
    return @owner_verdict if defined?(@owner_verdict)
    @owner_verdict = AuditLog.where(subject_type: "Call", subject_id: calls_of_number.select(:id), action: OWNER_VERDICTS)
                             .order(:created_at, :id).last
  end

  def calls_of_number = @call.tenant.calls.where(from_number: @call.from_number)
end
