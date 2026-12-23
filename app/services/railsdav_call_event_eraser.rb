# Takes a call that RailsdavCallEventReporter reported back out of railsdav
# (DELETE /api/call_events). Repeating it is harmless. Never raises.
class RailsdavCallEventEraser
  def self.call(call_id:, username: nil)
    response = HTTParty.delete(
      "#{ENV["RAILSDAV_API_URL"].to_s.strip.chomp("/")}/api/call_events",
      body: { call_id: call_id.to_s.first(RailsdavCallEventReporter::CALL_ID_MAX), username: username.presence }.compact.to_json,
      headers: {
        "Authorization" => "Bearer #{ENV["RAILSDAV_API_TOKEN"]}",
        "Content-Type"  => "application/json",
        "Accept"        => "application/json",
        "X-Request-ID"  => Current.request_id.to_s
      },
      open_timeout: 1,
      read_timeout: 4
    )
    response.success? ? { ok: true } : { ok: false, error: "http_#{response.code}" }
  rescue *RailsdavCallEventReporter::TRANSPORT_ERRORS => e
    { ok: false, error: e.class.name }
  end
end
