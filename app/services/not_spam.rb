# The owner says that a call was not spam, from the console (`actor`) or with
# the button of a push (no actor).
class NotSpam
  # False when the number stays blocked: clearing this call alone would leave
  # the next ones rejected, unannounced.
  def self.call(call, actor: nil) = new(call, actor: actor).call

  def initialize(call, actor:)
    @call   = call
    @actor  = actor
    @source = actor ? "console" : "ntfy"
  end

  def call
    was_spam = @call.spam?
    @call.update!(status: :legit)
    # Marked by mistake: the messages that settled wait for the owner again.
    @call.reopen! if was_spam
    # Teaches the classifier (ClassifierFeedback).
    AuditLog.record(action: "mark_legit", subject: @call, tenant: @call.tenant, actor: @actor,
                    source: @source, from: @call.from_number)
    EndSpamResponse.call(@call)
    unblock
  end

  private

  # Sends a blocked number back to the assistant.
  def unblock
    contact = @call.contact || @call.tenant.contacts.find_by(phone: @call.from_number)
    return true unless contact && (contact.blacklisted? || auto_blocked?(contact))
    ContactPolicySetter.call(tenant: @call.tenant, phone: @call.from_number, policy: "screen",
                             source: @source, actor: @actor).ok?
  end

  # The local flag can miss an automatic block that is still on its way to the
  # address book. Unless the owner has let the number through since.
  def auto_blocked?(contact)
    return false if contact.whitelisted?
    decision = AuditLog.where(action: ContactPolicySetter::AUDIT_ACTION, subject_type: "Contact", subject_id: contact.id)
                       .order(:created_at, :id).last
    decision.present? && decision.metadata.values_at("policy", "source") == %w[block auto_blacklist]
  end
end
