class RailsdavCallEventReporter
  # Tells railsdav that a call finished (POST /api/call_events), so it can
  # auto-capture an unknown caller or copy a family member's contact. Same auth
  # as RailsdavPolicyClient. Best-effort: never raises; {ok:false} carries
  # `retryable: true` when the failure is transient (5xx / 429 / transport), so
  # RailsdavCallEventJob knows whether a retry can help.

  SUMMARY_MAX = 500
  NAME_MAX    = 120
  CALL_ID_MAX = 100
  ACTION_FORMAT = /\A[a-z_]{1,20}\z/

  TRANSPORT_ERRORS = [
    Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, HTTParty::Error
  ].freeze

  def self.report(phone:, status:, username: nil, call_id: nil, summary: nil,
                  caller_name: nil, caller_organization: nil, occurred_at: nil, call_url: nil)
    new(phone: phone, status: status, username: username, call_id: call_id, summary: summary,
        caller_name: caller_name, caller_organization: caller_organization,
        occurred_at: occurred_at, call_url: call_url).report
  end

  def initialize(phone:, status:, username:, call_id:, summary:, caller_name:, caller_organization:, occurred_at:, call_url:)
    @phone               = phone.to_s
    @status              = status.to_s
    @username            = username.to_s
    @call_id             = call_id.to_s.first(CALL_ID_MAX)
    @summary             = clean(summary, SUMMARY_MAX)
    @caller_name         = clean(caller_name, NAME_MAX)
    @caller_organization = clean(caller_organization, NAME_MAX)
    @occurred_at         = occurred_at.respond_to?(:iso8601) ? occurred_at.iso8601 : occurred_at.to_s
    @call_url            = call_url
  end

  def report
    return failure("missing phone")  if @phone.blank?
    e164 = PhoneNumberNormalizer.e164(@phone)
    return failure("invalid_phone")  unless e164
    return failure("missing status") if @status.blank?
    base  = ENV["RAILSDAV_API_URL"].to_s.strip.chomp("/")
    token = ENV["RAILSDAV_API_TOKEN"].to_s
    return failure("missing config") if base.blank? || token.blank?

    body = { phone: e164, status: @status }
    body[:username]            = @username            if @username.present?
    body[:call_id]             = @call_id             if @call_id.present?
    body[:summary]             = @summary             if @summary
    body[:caller_name]         = @caller_name         if @caller_name
    body[:caller_organization] = @caller_organization if @caller_organization
    body[:occurred_at]         = @occurred_at         if @occurred_at.present?
    body[:call_url]            = @call_url            if @call_url.present?

    response = HTTParty.post(
      "#{base}/api/call_events",
      body: body.to_json,
      headers: {
        "Authorization" => "Bearer #{token}",
        "Content-Type"  => "application/json",
        "Accept"        => "application/json",
        "X-Request-ID"  => Current.request_id.to_s
      },
      open_timeout: 1,
      read_timeout: 4
    )

    if response.success?
      { ok: true, action: action_from(response.body) }
    else
      Rails.logger.warn("RailsdavCallEventReporter post → #{response.code}: #{response.body.to_s.first(300)}")
      failure("http_#{response.code}", retryable: response.code >= 500 || response.code == 429)
    end
  rescue *TRANSPORT_ERRORS => e
    Rails.logger.warn("RailsdavCallEventReporter post failed: #{e.class}: #{e.message}")
    failure(e.class.name, retryable: true)
  end

  private

  # Caller speech relayed by the LLM is untrusted: one clean line, capped, and
  # nil (key omitted) when nothing printable is left.
  def clean(value, max)
    return nil unless value.is_a?(String)
    value.gsub(/[\x00-\x1F\x7F]+/, " ").squish.first(max).strip.presence
  end

  # The response body is read raw (not via HTTParty's content-type parser) so a
  # malformed 200 body degrades to action: nil instead of raising.
  def action_from(raw)
    action = JSON.parse(raw.to_s)["action"]
    action if action.is_a?(String) && action.match?(ACTION_FORMAT)
  rescue JSON::ParserError, NoMethodError, TypeError
    nil
  end

  def failure(reason, retryable: false)
    result = { ok: false, error: reason }
    result[:retryable] = true if retryable
    result
  end
end
