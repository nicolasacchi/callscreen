# What happens when a number calls, and who decided it, for the console. Same
# order as CallPolicy, without what depends on the moment of the call (burst
# limit, call mode).
class CurrentCallPolicy
  attr_reader :policy, :source

  def self.for(tenant:, phone:)
    new(tenant: tenant, phone: phone)
  end

  def initialize(tenant:, phone:)
    @tenant    = tenant
    @phone     = PhoneNumberNormalizer.e164(phone)
    @connected = RailsdavPolicyClient.available_for?(tenant)
    @external  = RailsdavContactsClient::MISS
    unless @phone
      @policy = old_unlistable_choice(phone)
      return
    end

    @external = RailsdavContactsClient.lookup_for(tenant, @phone)
    @policy, @source = @external.decides? ? railsdav_decision : local_decision
  end

  # Without a usable number `policy` is nil, or a choice from the past that is
  # still in force and can only be taken back.
  def listable? = @phone.present?

  # Only railsdav can store "voicemail", and only a number it knows has a group
  # or an address book to inherit from.
  def choices
    choices = ContactPolicySetter::POLICIES
    choices -= [ "voicemail" ] unless @connected
    choices -= [ "inherit" ] unless @external.own?
    choices
  end

  def group       = @external.policy_group
  def addressbook = @external.addressbook
  def contact_url = @external.contact_url

  private

  def old_unlistable_choice(phone)
    contact = @tenant.contacts.find_by(phone: PhoneNumberNormalizer.normalize(phone))
    if contact&.blacklisted? then "block"
    elsif contact&.whitelisted? then "allow"
    end
  end

  def railsdav_decision
    policy = @external.policy || "screen"
    return %w[block rule] if policy == "screen" && rule&.action_block?
    [ policy, @external.policy_source ]
  end

  def local_decision
    contact = @tenant.contacts.find_by(phone: @phone)
    saved_here = unanswered? ? "unreachable" : "local"
    return [ "block", saved_here ] if contact&.blacklisted?
    return [ "allow", saved_here ] if contact&.whitelisted?
    return %w[block spam_list] if @external.spam_global?
    return %w[block rule] if rule&.action_block?
    return %w[allow rule] if rule&.action_allow?
    [ "screen", unanswered? ? "unreachable_default" : "default" ]
  end

  # The client returns MISS itself only when railsdav gave no usable answer; "not
  # in the address book" is a result of its own.
  def unanswered?
    @connected && @external.equal?(RailsdavContactsClient::MISS)
  end

  def rule
    return @rule if defined?(@rule)
    @rule = @tenant.rules.active.find { |r| r.matches_number?(@phone) }
  end
end
