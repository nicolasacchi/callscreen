# The one way to change what happens when a number calls: from the console, an
# ntfy button or the auto-blacklist. railsdav holds the decision; the flags on
# Contact are a local copy for when it does not answer.
class ContactPolicySetter
  POLICIES = %w[allow screen voicemail block inherit].freeze
  AUDIT_ACTION = "set_call_policy".freeze

  Result = Struct.new(:ok, :error, :contact, :pending, keyword_init: true) do
    def ok? = ok
    def pending? = pending
  end

  def self.call(tenant:, phone:, policy:, source:, name: nil, actor: nil)
    new(tenant: tenant, phone: phone, policy: policy, source: source, name: name, actor: actor).call
  end

  def initialize(tenant:, phone:, policy:, source:, name:, actor:)
    @tenant = tenant
    @given  = phone
    @phone  = PhoneNumberNormalizer.e164(phone)
    @policy = policy.to_s
    @source = source
    @name   = name
    @actor  = actor
  end

  def call
    return failure("invalid_policy") unless POLICIES.include?(@policy)
    return clear_unlistable unless @phone

    contact, decision = save_local_copy { @tenant.contacts.find_or_create_by!(phone: @phone) }
    Result.new(ok: true, contact: contact, pending: !tell_railsdav(contact, decision))
  end

  private

  # Withheld callers share one contact: a choice for it would hit them all. One
  # made in the past can only be taken back.
  def clear_unlistable
    contact = @tenant.contacts.find_by(phone: PhoneNumberNormalizer.normalize(@given)) if @policy == "screen"
    return failure("unlistable") unless contact&.whitelisted? || contact&.blacklisted?

    save_local_copy { contact }
    Result.new(ok: true, contact: contact, pending: false)
  end

  def save_local_copy
    Contact.transaction do
      contact = yield
      contact.update!(whitelisted: @policy == "allow", blacklisted: @policy == "block")
      decision = AuditLog.record(action: AUDIT_ACTION, subject: contact, tenant: @tenant, actor: @actor,
                                 policy: @policy, source: @source, from: contact.phone)
      [ contact, decision ]
    end
  end

  # True when railsdav has the decision, or has no part in it.
  def tell_railsdav(contact, decision)
    return true unless RailsdavPolicyClient.available_for?(@tenant)
    name = @name.presence || contact.name
    return true if RailsdavPolicyClient.set(phone: @phone, policy: @policy, decided_at: decision.created_at,
                                            name: name, username: @tenant.railsdav_username)[:ok]
    RailsdavPolicyJob.deliver_later(decision, name)
    false
  end

  def failure(error)
    Result.new(ok: false, error: error, pending: false)
  end
end
