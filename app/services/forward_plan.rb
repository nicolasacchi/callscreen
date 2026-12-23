# Which phone to ring for a caller who is let through, and whether ringing it
# makes sense: a phone that has just diverted the call to us would only divert
# it to us again.
class ForwardPlan
  SIP_URI = /\Asips?:/i

  # Diversion causes (RFC 4458): 302 is "divert everything". Every failure code
  # (404 unavailable, 408 no answer, 480/487 declined, 486 busy, 503 not
  # reachable) means the network tried the phone first.
  UNCONDITIONAL_CAUSE = 302
  TRIED_CAUSES = (400..699)

  Plan = Struct.new(:target, :skip, keyword_init: true) do
    def ring? = skip.nil?
  end

  def self.for(tenant:, sip_headers:, from:)
    # FORWARD_NUMBER is the operator's phone: last resort, for a tenant with no
    # number of its own.
    target = tenant.forward_back_number.presence || tenant.mobile_number.presence || ENV["FORWARD_NUMBER"].presence
    Plan.new(target: target, skip: skip_reason(target, sip_headers, from))
  end

  def self.skip_reason(target, sip_headers, from)
    return "no_target" if target.nil?
    return if target.match?(SIP_URI)

    number = PhoneNumberNormalizer.normalize(target)
    return "own_number" if number == PhoneNumberNormalizer.normalize(from)
    return unless number == SipHeadersParser.original_called_number(sip_headers)

    case SipHeadersParser.redirect_cause(sip_headers)
    when UNCONDITIONAL_CAUSE then "diverts_everything"
    when TRIED_CAUSES        then "already_rang"
    end
  end
  private_class_method :skip_reason
end
