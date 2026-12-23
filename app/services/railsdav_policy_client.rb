# Writes a decision about a number to railsdav (POST /api/contacts/set_policy).
# Never raises; {ok: false} carries `retryable: true` when a later attempt can
# help (5xx / 429 / transport). railsdav compares `decided_at` with its own
# latest choice and keeps the newer one, which is a success here too.
class RailsdavPolicyClient
  def self.available_for?(tenant)
    return false if ENV["RAILSDAV_API_URL"].to_s.strip.blank? || ENV["RAILSDAV_API_TOKEN"].blank?
    RailsdavCallEventJob.reportable_tenant?(tenant)
  end

  def self.set(phone:, policy:, decided_at:, name: nil, username: nil)
    new(phone: phone, policy: policy, decided_at: decided_at, name: name, username: username).set
  end

  def initialize(phone:, policy:, decided_at:, name:, username:)
    @body = { phone: phone, policy: policy, decided_at: decided_at.iso8601(6),
              name: name.presence, username: username.presence }.compact
  end

  def set
    response = HTTParty.post(
      "#{ENV["RAILSDAV_API_URL"].to_s.strip.chomp("/")}/api/contacts/set_policy",
      body: @body.to_json,
      headers: {
        "Authorization" => "Bearer #{ENV["RAILSDAV_API_TOKEN"]}",
        "Content-Type"  => "application/json",
        "Accept"        => "application/json",
        "X-Request-ID"  => Current.request_id.to_s
      },
      # Somebody is waiting for the page or the ntfy button: 3 s in total.
      open_timeout: 1,
      read_timeout: 2
    )
    return { ok: true } if response.success?

    Rails.logger.warn("RailsdavPolicyClient post → #{response.code}: #{response.body.to_s.first(300)}")
    { ok: false, error: "http_#{response.code}", retryable: response.code >= 500 || response.code == 429 }
  rescue *RailsdavCallEventReporter::TRANSPORT_ERRORS => e
    Rails.logger.warn("RailsdavPolicyClient post failed: #{e.class}: #{e.message}")
    { ok: false, error: e.class.name, retryable: true }
  end
end
