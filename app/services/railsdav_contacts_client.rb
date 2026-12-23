class RailsdavContactsClient
  Result = Struct.new(:matched?, :name, :policy, :addressbook, :contact_id, :kind, :groups, :spam_global, :spam_metadata,
                      :via, :origin, :family_member, :policy_source, :policy_group, :contact_url,
                      keyword_init: true) do
    alias_method :match?, :matched?

    def spam_global?
      spam_global == true
    end

    # The matched contact was created by railsdav itself from an unknown
    # caller's own words + an online lookup: unverified, NOT operator-saved.
    def auto_caller?
      origin == "caller"
    end

    # Matched in a family member's address book, not the operator's own.
    def via_family?
      via == "family"
    end

    # Matched in the operator's own address book.
    def own?
      matched? && !via_family?
    end

    # In the operator's own book because somebody put it there.
    def saved?
      own? && !auto_caller?
    end

    # The address book is the only truth for a number its owner saved. A contact
    # railsdav created by itself (from an unknown caller or a relative's book,
    # and nobody has reviewed it) counts only once somebody has chosen for it or
    # for a group it was put in: its own "screen" has the source "automatic".
    def decides?
      own? && (origin.nil? || %w[contact group].include?(policy_source))
    end

    # The same contact with a choice railsdav has not taken yet. What the contact
    # would inherit is not known here, so until then it is screened.
    def with_choice(choice)
      inherits = choice == "inherit"
      dup.tap do |result|
        result.policy = inherits ? "screen" : choice
        result.policy_source = inherits ? "addressbook" : "contact"
        result.policy_group = nil
      end
    end
  end
  MISS = Result.new(matched?: false, name: nil, policy: nil, addressbook: nil, contact_id: nil, kind: nil, groups: [],
                    spam_global: false, spam_metadata: {}, via: nil, origin: nil, family_member: nil,
                    policy_source: nil, policy_group: nil, contact_url: nil).freeze

  ALLOWED_POLICIES = %w[screen allow voicemail block].freeze
  ALLOWED_POLICY_SOURCES = %w[contact group addressbook].freeze
  ALLOWED_VIA      = %w[own family].freeze
  ALLOWED_ORIGINS  = %w[caller family].freeze
  MAX_STRING_LEN = 200
  MAX_URL_LEN = 500
  MAX_GROUPS = 20
  SPAM_METADATA_KEYS = %w[first_reported_at last_seen_at source report_count notes].freeze
  # This lookup sits on the synchronous webhook hot path, in front of
  # cc_client.answer, holding one of only ~3 Puma threads. A tight timeout
  # bounds tail latency if railsdav is slow; the result degrades gracefully to
  # MISS (the contact's local flags then decide).
  LOOKUP_TIMEOUT_SECS = Float(ENV.fetch("RAILSDAV_LOOKUP_TIMEOUT", "1.5"))
  # Split the connect phase from the read so a railsdav that's simply down
  # (refused/no route) fails in <100ms instead of burning the full read budget
  # while holding 1 of ~3 Puma threads. MISS is the designed safe-degrade.
  OPEN_TIMEOUT_SECS = Float(ENV.fetch("RAILSDAV_LOOKUP_OPEN_TIMEOUT", "0.5"))

  def self.lookup(phone, username: nil)
    new(phone, username: username).lookup
  end

  # The lookup for a call to this tenant. Without a username railsdav answers
  # from its default user's address book, which only the default tenant may use:
  # for any other tenant just the global spam verdict is kept. A choice the
  # owner made here and railsdav has not taken yet replaces the outdated one.
  def self.lookup_for(tenant, phone)
    result = lookup(phone, username: tenant.railsdav_username)
    return result unless result.matched?
    unless RailsdavPolicyClient.available_for?(tenant)
      return Result.new(**MISS.to_h, spam_global: result.spam_global, spam_metadata: result.spam_metadata)
    end

    choice = RailsdavPolicyJob.outstanding_choice(tenant.contacts.find_by(phone: phone)) if result.own?
    choice ? result.with_choice(choice) : result
  end

  def initialize(phone, username: nil)
    @phone    = phone.to_s
    @username = username.to_s
  end

  def lookup
    return MISS if @phone.blank?
    # Don't spend a hot-path HTTP call on a value railsdav would only answer
    # match:false for — anonymous/withheld/shortcode From numbers aren't E.164.
    return MISS unless PhoneNumberNormalizer.e164(@phone)

    base  = ENV["RAILSDAV_API_URL"].to_s.strip.chomp("/")
    token = ENV["RAILSDAV_API_TOKEN"].to_s
    return MISS if base.blank? || token.blank?

    query = { phone: @phone }
    query[:username] = @username if @username.present?

    response = HTTParty.get(
      "#{base}/api/contact_lookup",
      query: query,
      headers: {
        "Authorization" => "Bearer #{token}",
        "Accept" => "application/json",
        "X-Request-ID" => Current.request_id.to_s
      },
      open_timeout: OPEN_TIMEOUT_SECS,
      read_timeout: LOOKUP_TIMEOUT_SECS,
      # Net::HTTP silently retries an idempotent GET once after a read timeout,
      # which would double the time a ringing caller waits.
      max_retries: 0
    )

    return MISS unless response.success?

    body = response.parsed_response
    return MISS unless body.is_a?(Hash)

    spam_global   = body["spam_global"] == true
    spam_metadata = sanitize_spam_metadata(body["spam_metadata"])

    # Number is not in any address book but might still be in the global
    # spam DB — most spam calls fall in this branch. Return a Result with
    # `matched?: false` but `spam_global` populated, so CallPolicy can reject
    # numbers we have no contact for.
    unless body["match"]
      return Result.new(
        matched?: false, name: nil, policy: nil, addressbook: nil, contact_id: nil,
        kind: nil, groups: [], spam_global: spam_global, spam_metadata: spam_metadata
      )
    end

    policy = body["policy"].to_s
    policy = nil unless ALLOWED_POLICIES.include?(policy)
    via = allowlisted(body["via"], ALLOWED_VIA)
    # An older railsdav does not say where the policy comes from; "automatic"
    # (nobody has decided) counts as the book's default too.
    policy_source = allowlisted(body["policy_source"], ALLOWED_POLICY_SOURCES) || "addressbook" unless via == "family"

    Result.new(
      matched?: true,
      name: contact_name(body["name"]),
      policy: policy,
      addressbook: sanitize_string(body["addressbook"]),
      contact_id: (body["contact_id"] if body["contact_id"].is_a?(Integer)),
      kind: sanitize_string(body["kind"]),
      groups: sanitize_groups(body["groups"]),
      spam_global: spam_global,
      spam_metadata: spam_metadata,
      via: via,
      origin: allowlisted(body["origin"], ALLOWED_ORIGINS),
      family_member: sanitize_string(body["family_member"]),
      policy_source: policy_source,
      policy_group: sanitize_string(body["policy_group"]),
      contact_url: http_url(body["contact_url"])
    )
  # StandardError, not a list: this runs while a caller waits to be answered,
  # and anything raised here — a reply of the wrong shape included — would
  # leave the call with no answer or reject command at all.
  rescue StandardError => e
    Rails.logger.warn("RailsdavContactsClient lookup failed: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
    MISS
  end

  private

  # Strip control chars (CRLF, NUL, anything below 0x20 plus DEL) and cap
  # length. Defends against log/UI/ntfy injection if railsdav is ever
  # compromised or fed adversarial vCard input.
  def sanitize_string(value)
    return nil if value.nil?
    cleaned = value.to_s.gsub(/[\r\n\x00-\x1F\x7F]/, "").strip
    return nil if cleaned.empty?
    cleaned.first(MAX_STRING_LEN)
  end

  # Shown as a link in the console and in pushes, so nothing but http(s).
  def http_url(value)
    return unless value.is_a?(String) && value.length <= MAX_URL_LEN
    uri = URI.parse(value)
    value if uri.is_a?(URI::HTTP) && uri.host.present?
  rescue URI::Error
    nil
  end

  # A contact railsdav captured from a caller who gave no name is named after
  # the number itself; that is not a name to show or adopt.
  def contact_name(value)
    name = sanitize_string(value)
    name if name&.match?(/\p{L}/)
  end

  # The allowlist's own (frozen) entry, or nil for anything else — a missing
  # key (older railsdav), an unknown value, or a non-string.
  def allowlisted(value, allowed)
    allowed.find { |v| v == value }
  end

  # Bounded, sanitized list of group names (vCard CATEGORIES). Caps count + each
  # element so an adversarial/huge response can't bloat the persisted snapshot
  # or the classifier prompt.
  def sanitize_groups(value)
    Array(value).first(MAX_GROUPS).filter_map { |g| sanitize_string(g) }
  end

  # Coerce the spam_metadata field into a Hash with only the expected keys.
  # Anything unrecognized is dropped so adversarial railsdav responses
  # cannot bleed extra fields into AuditLog or NtfyNotifier.
  def sanitize_spam_metadata(value)
    return {} unless value.is_a?(Hash)
    out = {}
    out["first_reported_at"] = sanitize_string(value["first_reported_at"]) if value["first_reported_at"]
    out["last_seen_at"]      = sanitize_string(value["last_seen_at"])      if value["last_seen_at"]
    out["source"]            = sanitize_string(value["source"])            if value["source"]
    out["report_count"]      = value["report_count"]                       if value["report_count"].is_a?(Integer)
    out["notes"]             = sanitize_string(value["notes"])             if value["notes"]
    out
  end
end
