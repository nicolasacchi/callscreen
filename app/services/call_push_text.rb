# The words of a push about a call, in the owner's language. Values that come
# from outside (names, the caller's own claims) are bounded and kept on one
# line, so they cannot forge another line of the body.
class CallPushText
  VALUE_MAX = 120
  # Shorter than the title limit, so the words after the name survive.
  TITLE_NAME_MAX = 60
  WITHHELD = /\A(anonymous|restricted|private|unknown|unavailable)?\z/i

  attr_reader :call

  def initialize(call)
    @call   = call
    @locale = call.tenant.admin_locale
  end

  def t(key, **values)
    I18n.t(key, scope: :pushes, locale: @locale, **values)
  end

  # Somebody the owner saved or let through: no verdicts about them, and no
  # button to report them. The local whitelist counts for when the address book
  # does not know the number or did not answer.
  def known_caller?
    @call.saved_contact? || @call.contact&.whitelisted? || false
  end

  # Let through by the owner's choice for this person or their group, not by the
  # default of the address book.
  def chosen_caller?
    return true if @call.contact&.whitelisted?
    @call.external_policy == "allow" && %w[contact group].include?(@call.routing_basis)
  end

  # Stored as spam because of the burst limit, without a verdict about the
  # caller: neither the push nor its buttons may treat them as a spammer.
  def only_too_frequent?
    return @only_too_frequent if defined?(@only_too_frequent)
    @only_too_frequent = RepeatedCalls.only_too_frequent?(@call)
  end

  # Withheld callers share one allowance, so it need not be one insistent person.
  def withheld?
    @call.from_number.to_s.strip.match?(WITHHELD)
  end

  # Went to the assistant, not to the phone or straight to voicemail.
  def screened?
    %w[ring voicemail].exclude?(@call.routing_disposition)
  end

  # A stranger let through only because the owner was expecting a call. The mode
  # can be what let a saved contact through too.
  def open_mode?
    @call.routing_basis == "mode" && !known_caller?
  end

  # This call was the one too many: the number is blocked from here on.
  def auto_blocked?
    contact = @call.contact
    return false unless contact&.blacklisted?
    AuditLog.exists?(action: "auto_blacklist", subject_type: "Contact", subject_id: contact.id,
                     created_at: @call.created_at..)
  end

  def open_mode_line
    t(:open_mode_passed) if open_mode?
  end

  # `repeated` is a RepeatedCalls::Result.
  def repeated_line(repeated)
    ordinal = t("ordinals.#{repeated.count}", default: "").presence
    return t(:repeated_often, calls: repeated.count, count: repeated.minutes) unless ordinal
    t(:repeated, ordinal: ordinal, count: repeated.minutes)
  end

  # The second push about a call whose first one had to do without the words.
  def late_transcript_line
    t(:late_transcript) if @call.late_transcript?
  end

  def rang_unanswered?
    @call.routing_disposition == "ring" && @call.ring_skip.blank? && @call.ring_result != "answered"
  end

  def caller_name
    name = @call.contact&.name.presence || (@call.external_name if @call.saved_contact?)
    inline(name, max: TITLE_NAME_MAX) || number
  end

  # Number, what kind of number it is, and who it might be.
  def caller_lines(identity: true)
    lines = [ t(:from, number: number) ]
    lines << CallerNumberInfo.describe(@call.from_number, locale: @locale) unless known_caller?
    lines.concat(identity_lines) if identity
    lines.compact
  end

  # Every value here is unverified (an automatic capture, a family member's
  # book, the caller's own words) and is labelled as such.
  def identity_lines
    lines = []
    possible = nil
    if @call.external_origin == "caller"
      possible = inline(@call.external_name)
      lines << t(:possible_identity, name: possible) if possible
    elsif @call.family_contact?
      member = inline(@call.external_family_member)
      lines << (member ? t(:family_book_of, member: member) : t(:family_book))
    end
    if !known_caller? && @call.contact&.name.blank?
      # The captured name is usually what the caller said last time: saying it
      # twice in one push adds nothing.
      declared = [ inline(@call.declared_caller_name), inline(@call.declared_caller_org) ].compact
      declared.reject! { |value| possible && value.casecmp?(possible) }
      lines << t(:declared_identity, identity: declared.join(" — ")) if declared.any?
    end
    lines
  end

  # The caller's words, and in which language unless it is the owner's.
  def quote(text)
    language = @call.spoken_language_name
    language ? t(:quoted_in, language: language, text: text.strip) : t(:quoted, text: text.strip)
  end

  # nil when nobody judged the call.
  def verdict_line
    return unless @call.verdict?
    status = I18n.t(@call.status, scope: "admin.call_status", locale: @locale)
    return t(:verdict, status: status) unless @call.confidence_pct
    t(:verdict_with_confidence, status: status, percent: @call.confidence_pct)
  end

  # nil unless railsdav's shared spam list has this number.
  def global_spam_line
    return unless @call.spam_global?
    meta   = @call.spam_global_meta
    count  = meta["report_count"].to_i
    source = inline(meta["source"])
    parts  = [ t(:global_spam) ]
    parts << t(:global_spam_reports, count: count) if count.positive?
    parts << t(:global_spam_source, source: source) if source
    parts.join(" — ")
  end

  private

  def number
    withheld? ? t(:withheld) : inline(@call.from_number)
  end

  def inline(value, max: VALUE_MAX)
    value.to_s.gsub(/[[:cntrl:]\u2028\u2029]/, " ").squish.truncate(max, omission: "…").presence
  end
end
