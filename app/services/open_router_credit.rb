# The paid credit left on the OpenRouter account. The free models work without
# it; railsdav's online lookup of unknown numbers does not.
class OpenRouterCredit
  ENDPOINT = "https://openrouter.ai/api/v1/credits"

  # USD, or nil when it cannot be read: no key, no answer, or a key that is not
  # allowed to see the balance (some organization keys).
  def self.remaining
    key = ENV["OPENROUTER_API_KEY"]
    return if key.blank?

    response = HTTParty.get(ENDPOINT, headers: { "Authorization" => "Bearer #{key}" }, timeout: 5)
    unless response.success?
      Rails.logger.warn("OpenRouterCredit: HTTP #{response.code}")
      return
    end

    data = JSON.parse(response.body).fetch("data")
    Float(data.fetch("total_credits")) - Float(data.fetch("total_usage"))
  rescue StandardError => e
    Rails.logger.warn("OpenRouterCredit: #{e.class}")
    nil
  end
end
