# The recordings Telnyx keeps of a call: ours, and the one of the whole call
# when the number is set to record everything.
class TelnyxRecordings
  class Error < StandardError; end

  URL = "https://api.telnyx.com/v2/recordings".freeze

  # Raises Error unless every recording of the call is gone.
  def self.delete_for(call_control_id)
    failed = ids_of(call_control_id).reject do |id|
      response = request(:delete, "#{URL}/#{id}")
      response.success? || response.code == 404
    end
    raise Error, "#{failed.size} recording(s) not deleted" if failed.any?
  end

  def self.ids_of(call_control_id)
    response = request(:get, URL, query: { filter: { call_control_id: call_control_id }, page: { size: 250 } })
    raise Error, "list: HTTP #{response.code}" unless response.success?

    # An ignored filter would list every recording of the account.
    JSON.parse(response.body).fetch("data").select { |recording| recording["call_control_id"] == call_control_id }
        .map { |recording| recording.fetch("id") }
  rescue JSON::ParserError, KeyError => e
    raise Error, "list: #{e.class}"
  end

  def self.request(verb, url, **options)
    raise Error, "missing api key" if ENV["TELNYX_API_KEY"].blank?
    HTTParty.public_send(verb, url, headers: { "Authorization" => "Bearer #{ENV["TELNYX_API_KEY"]}" },
                                    open_timeout: 5, read_timeout: 15, follow_redirects: false, **options)
  rescue *NetworkErrors::TRANSIENT, HTTParty::Error => e
    raise Error, e.class.name
  end
  private_class_method :ids_of, :request
end
