require "test_helper"

class OpenRouterCreditTest < ActiveSupport::TestCase
  test "is what was bought minus what was used" do
    stub_credits(status: 200, body: { data: { total_credits: 10, total_usage: 9.75 } }.to_json)

    assert_in_delta 0.25, OpenRouterCredit.remaining, 0.0001
    assert_requested :get, OpenRouterCredit::ENDPOINT,
                     headers: { "Authorization" => "Bearer #{ENV.fetch("OPENROUTER_API_KEY")}" }
  end

  test "is unknown, not zero, when the balance cannot be read" do
    [
      { status: 403, body: { error: { message: "Only management keys can perform this operation" } }.to_json },
      { status: 200, body: "<html>maintenance</html>" },
      { status: 200, body: { data: { total_credits: 10 } }.to_json },
      { status: 200, body: { data: { total_credits: nil, total_usage: nil } }.to_json }
    ].each do |answer|
      stub_credits(**answer)
      assert_nil OpenRouterCredit.remaining, "expected nil for #{answer.inspect}"
    end

    stub_request(:get, OpenRouterCredit::ENDPOINT).to_timeout
    assert_nil OpenRouterCredit.remaining
  end

  test "asks nothing without an API key" do
    previous = ENV["OPENROUTER_API_KEY"]
    ENV["OPENROUTER_API_KEY"] = ""

    assert_nil OpenRouterCredit.remaining
    assert_not_requested :get, OpenRouterCredit::ENDPOINT
  ensure
    ENV["OPENROUTER_API_KEY"] = previous
  end

  private

  def stub_credits(**answer)
    stub_request(:get, OpenRouterCredit::ENDPOINT).to_return(**answer)
  end
end
