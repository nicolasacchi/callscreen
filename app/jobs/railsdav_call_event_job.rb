# Reports a finished, non-spam call to railsdav (POST /api/call_events) off the
# webhook path, so railsdav can list it on a saved contact, auto-capture the
# unknown caller or copy a family member's contact. Best-effort and unaudited
# (one per call would flood AuditLog); railsdav dedupes repeats on the call id.
class RailsdavCallEventJob < ApplicationJob
  class DeliveryError < StandardError; end

  REPORTABLE_STATUSES = %w[legit uncertain unknown voicemail completed].freeze
  # A call already reported and then marked spam is reported once more, so
  # railsdav can take the caller it captured back out of the address book.
  RETRACTION_STATUS = "spam".freeze

  queue_as :default
  discard_on ActiveRecord::RecordNotFound

  retry_on DeliveryError, wait: :polynomially_longer, attempts: 3 do |job, error|
    Rails.logger.warn("RailsdavCallEventJob gave up after retries: #{error.message}")
  end

  # Guard at the enqueue site (runs on every Call status change): no job for
  # deployments without railsdav, non-reportable statuses, or anonymous/non-E.164
  # callers railsdav would reject anyway. `was` is the status the call had
  # before this change: spam is reported only as the correction of a call that
  # was reportable (and so may have been captured) — never on its own.
  def self.maybe_enqueue(call, was: nil)
    return if call.nil?
    return if ENV["RAILSDAV_API_URL"].to_s.strip.blank?
    retraction = call.status == RETRACTION_STATUS && REPORTABLE_STATUSES.include?(was.to_s)
    return unless retraction || REPORTABLE_STATUSES.include?(call.status)
    return unless PhoneNumberNormalizer.e164(call.from_number)
    return unless reportable_tenant?(call.tenant)
    perform_later(call.id)
  end

  # railsdav files an event with no username under its pinned default user.
  # Only the default tenant may rely on that pin: any other tenant without a
  # railsdav_username would write its callers into the operator's address book.
  def self.reportable_tenant?(tenant)
    return false if tenant.nil?
    tenant.railsdav_username.present? || tenant.default?
  end

  def perform(call_id)
    call = Call.find(call_id)
    # The status can change between enqueue and perform (e.g. the operator
    # marks the call spam from ntfy). Whatever it is now is what railsdav gets:
    # it never captures on spam, and removes an unreviewed capture instead.
    return unless REPORTABLE_STATUSES.include?(call.status) || call.status == RETRACTION_STATUS
    return unless self.class.reportable_tenant?(call.tenant)

    result = RailsdavCallEventReporter.report(
      phone:               call.from_number,
      status:              call.status,
      username:            call.tenant&.railsdav_username,
      call_id:             call.call_sid,
      summary:             call.ai_summary,
      caller_name:         call.ai_classification&.dig("caller_name"),
      caller_organization: call.ai_classification&.dig("caller_org"),
      occurred_at:         call.created_at.iso8601,
      call_url:            call_url(call)
    )
    return if result[:ok]
    raise DeliveryError, "railsdav call event failed for call #{call_id}: #{result[:error]}" if result[:retryable]
    Rails.logger.warn("RailsdavCallEventJob: call event rejected for call #{call_id}: #{result[:error]}")
  end

  private

  def call_url(call)
    base = ENV["APP_DOMAIN"].presence
    "#{base.chomp("/")}/admin/calls/#{call.id}" if base
  end
end
