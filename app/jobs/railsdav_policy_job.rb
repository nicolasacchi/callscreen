# Repeats a decision railsdav did not take at once (see ContactPolicySetter).
# Works from the decision's audit entry, so that a late retry never overwrites a
# newer decision: one made here is found below, one made in the address book by
# railsdav itself, from the time of this one.
class RailsdavPolicyJob < ApplicationJob
  class DeliveryError < StandardError; end

  queue_as :default
  discard_on ActiveRecord::RecordNotFound

  retry_on DeliveryError, wait: :polynomially_longer, attempts: 8 do |_job, error|
    report_lost(error.message)
  end

  # Longer than all attempts take together, so a job that died without a word
  # does not overrule the address book for ever.
  OUTSTANDING_FOR = 6.hours

  def self.deliver_later(decision, name)
    decision.update!(metadata: decision.metadata.merge("undelivered" => true))
    perform_later(decision.id, name)
  end

  # The latest decision about this contact while railsdav has not taken it, else
  # nil: until then, what railsdav says about them is outdated.
  def self.outstanding_choice(contact)
    return if contact.nil?
    latest = AuditLog.where(action: ContactPolicySetter::AUDIT_ACTION, subject_type: "Contact", subject_id: contact.id)
                     .order(:id).last
    latest.metadata["policy"] if latest && latest.metadata["undelivered"] && latest.created_at > OUTSTANDING_FOR.ago
  end

  def self.report_lost(message)
    Rails.logger.error("RailsdavPolicyJob: #{message}")
    Sentry.capture_message("RailsdavPolicyJob: #{message}") if defined?(Sentry)
  end

  def perform(decision_id, name = nil)
    decision = AuditLog.find(decision_id)
    return if superseded?(decision)

    contact = Contact.find(decision.subject_id)
    result = RailsdavPolicyClient.set(phone: contact.phone, policy: decision.metadata["policy"],
                                      decided_at: decision.created_at, name: name,
                                      username: contact.tenant.railsdav_username)
    message = "decision #{decision_id} for contact #{contact.id} not saved in railsdav: #{result[:error]}"
    raise DeliveryError, message if result[:retryable]

    decision.update!(metadata: decision.metadata.except("undelivered"))
    self.class.report_lost(message) unless result[:ok]
  end

  private

  def superseded?(decision)
    AuditLog.where(action: decision.action, subject_type: "Contact", subject_id: decision.subject_id)
            .where("id > ?", decision.id).exists?
  end
end
