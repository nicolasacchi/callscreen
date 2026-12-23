# Decides what happens to an inbound call. Pure: it reads its arguments and
# counts recent calls; the controller applies the decision and bumps a matched
# rule's hit_count.
class CallPolicy
  # Per-caller burst window. NB: tenant.max_calls_per_caller_per_day is a
  # historical misnomer — the cap is enforced over this short window, not 24h.
  RATE_LIMIT_WINDOW = 15.minutes

  # basis names who decided: "contact", "group", "addressbook", "whitelist",
  # "rule", "mode" or "default"; nil for spam, which has reason and source.
  Decision = Struct.new(:disposition, :basis, :reason, :source, :force_silent, :notify, :rule, keyword_init: true) do
    def spam?      = disposition == :spam
    def allow?     = disposition == :allow
    def voicemail? = disposition == :voicemail
    def answer?    = disposition == :answer
  end

  def self.decide(contact:, tenant:, external:, from:, mode: "normal")
    new(contact: contact, tenant: tenant, external: external, from: from, mode: mode).decide
  end

  def initialize(contact:, tenant:, external:, from:, mode:)
    @contact  = contact
    @tenant   = tenant
    @external = external
    @from     = from
    @mode     = mode
  end

  def decide
    block = owner_block
    if rate_limited?
      # Always silent regardless of spam_response_mode — engaging a caller who
      # hammers us would self-DoS our Telnyx bill.
      return block.tap { |decision| decision.force_silent = true } if block
      limit = @tenant.max_calls_per_caller_per_day || 10
      return spam("Rate limited (#{limit} or more calls in 15 min)", "rate_limit", force_silent: true)
    end

    block || apply_mode(@external.decides? ? address_book_decision : local_decision)
  end

  private

  # No push: the owner doesn't want one every time a blocked number dials, and
  # least of all when it dials often.
  def owner_block
    if @external.decides?
      return unless @external.policy == "block"
      spam("Railsdav policy: block (#{@external.addressbook})", "railsdav", notify: false)
    elsif @contact.blacklisted?
      spam("Contact blacklisted by operator", "blacklist", notify: false)
    end
  end

  def address_book_decision
    basis = @external.policy_source
    case @external.policy
    when "allow"     then Decision.new(disposition: :allow, basis: basis)
    when "voicemail" then Decision.new(disposition: :voicemail, basis: basis)
    else
      rule = matching_rule
      rule&.action_block? ? rule_block(rule) : Decision.new(disposition: :answer, basis: basis)
    end
  end

  def local_decision
    return Decision.new(disposition: :allow, basis: "whitelist") if @contact.whitelisted?
    return spam(spam_global_reason, "spam_db_global") if @external.spam_global?

    if (rule = matching_rule)
      return rule_block(rule) if rule.action_block?
      return Decision.new(disposition: :allow, basis: "rule", rule: rule)
    end

    Decision.new(disposition: :answer, basis: "default")
  end

  def apply_mode(decision)
    if @mode == "quiet" && decision.allow? && decision.basis == "addressbook"
      Decision.new(disposition: :voicemail, basis: decision.basis)
    elsif @mode == "open" && decision.answer? && %w[default addressbook].include?(decision.basis)
      Decision.new(disposition: :allow, basis: "mode")
    else
      decision
    end
  end

  def spam(reason, source, force_silent: false, notify: true, rule: nil)
    Decision.new(disposition: :spam, reason: reason, source: source,
                 force_silent: force_silent, notify: notify, rule: rule)
  end

  def rule_block(rule)
    spam("Tenant rule blocked", "rule", force_silent: true, rule: rule)
  end

  def rate_limited?
    return false if rate_limit_exempt?
    limit = (@tenant.max_calls_per_caller_per_day || 10).to_i
    return false if limit <= 0
    # Counted by number, not through the contact: a rejected unknown caller has
    # none. Withheld callers all carry the same from_number and so share one
    # allowance. The in-flight call is not in the count (TelnyxController
    # decides before persisting the Call row), so >= is the exact boundary: the
    # (limit+1)-th call inside the window is the first one rejected.
    @tenant.calls.where(from_number: @from, created_at: RATE_LIMIT_WINDOW.ago..).count >= limit
  end

  def rate_limit_exempt?
    return %w[allow voicemail].include?(@external.policy) if @external.decides?
    @contact.whitelisted?
  end

  def matching_rule
    @tenant.rules.active.find { |r| r.matches_number?(@from) }
  end

  def spam_global_reason
    meta  = @external.spam_metadata || {}
    src   = meta["source"].to_s.presence
    count = meta["report_count"].to_i
    notes = meta["notes"].to_s.presence
    parts = [ "Global spam DB hit" ]
    parts << "source: #{src}" if src
    parts << "reports: #{count}" if count > 0
    parts << "note: #{notes}" if notes
    parts.join(" — ")
  end
end
