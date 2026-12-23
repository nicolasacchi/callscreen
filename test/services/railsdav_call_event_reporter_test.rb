require "test_helper"

class RailsdavCallEventReporterTest < ActiveSupport::TestCase
  BASE = "http://railsdav.test:3000"
  URL = "#{BASE}/api/call_events"
  TOKEN = "test-railsdav-token"
  PHONE = "+393331234567"

  setup do
    @prev_url = ENV["RAILSDAV_API_URL"]
    @prev_token = ENV["RAILSDAV_API_TOKEN"]
    ENV["RAILSDAV_API_URL"] = BASE
    ENV["RAILSDAV_API_TOKEN"] = TOKEN
  end

  teardown do
    ENV["RAILSDAV_API_URL"] = @prev_url
    ENV["RAILSDAV_API_TOKEN"] = @prev_token
  end

  test "POSTs every given field with bearer auth and returns railsdav's action" do
    sent = nil
    stub_request(:post, URL)
      .with(headers: { "Authorization" => "Bearer #{TOKEN}", "Content-Type" => "application/json" }) { |req| sent = JSON.parse(req.body) }
      .to_return(status: 200, body: { ok: true, action: "captured", contact_id: 7, reason: nil }.to_json)

    result = RailsdavCallEventReporter.report(
      phone: PHONE, status: "legit", username: "mario", call_id: "v3:abc",
      summary: "Chiede un preventivo.", caller_name: "Mario Rossi",
      caller_organization: "Idraulica Rossi", occurred_at: "2026-12-22T10:00:00Z",
      call_url: "https://calls.example.com/admin/calls/7"
    )

    assert_equal({ ok: true, action: "captured" }, result)
    assert_equal({
      "phone" => PHONE, "status" => "legit", "username" => "mario", "call_id" => "v3:abc",
      "summary" => "Chiede un preventivo.", "caller_name" => "Mario Rossi",
      "caller_organization" => "Idraulica Rossi", "occurred_at" => "2026-12-22T10:00:00Z",
      "call_url" => "https://calls.example.com/admin/calls/7"
    }, sent)
  end

  test "sends only phone and status when nothing else is present" do
    sent = nil
    stub_request(:post, URL).with { |req| sent = JSON.parse(req.body) }
      .to_return(status: 200, body: { ok: true, action: "known" }.to_json)

    RailsdavCallEventReporter.report(phone: PHONE, status: "completed", username: "", summary: nil, caller_name: " ")

    assert_equal({ "phone" => PHONE, "status" => "completed" }, sent)
  end

  test "an action outside the expected format is dropped, the report still succeeds" do
    stub_request(:post, URL).to_return(status: 200, body: { ok: true, action: "<b>Captured</b>" }.to_json)
    assert_equal({ ok: true, action: nil }, RailsdavCallEventReporter.report(phone: PHONE, status: "legit"))
  end

  test "a 200 with an unparseable body succeeds without an action" do
    stub_request(:post, URL).to_return(status: 200, body: "<html>proxy</html>")
    assert_equal({ ok: true, action: nil }, RailsdavCallEventReporter.report(phone: PHONE, status: "legit"))
  end

  test "an anonymous or invalid phone fails without calling railsdav" do
    [ "anonymous", "", nil, "+1" ].each do |phone|
      result = RailsdavCallEventReporter.report(phone: phone, status: "legit")
      refute result[:ok], "expected #{phone.inspect} to be rejected"
      assert result[:error].present?
      refute result[:retryable]
    end
    assert_not_requested :post, URL
  end

  test "a blank status fails without calling railsdav" do
    refute RailsdavCallEventReporter.report(phone: PHONE, status: "")[:ok]
    assert_not_requested :post, URL
  end

  test "missing URL or token fails without calling railsdav" do
    ENV["RAILSDAV_API_URL"] = ""
    refute RailsdavCallEventReporter.report(phone: PHONE, status: "legit")[:ok]

    ENV["RAILSDAV_API_URL"] = BASE
    ENV["RAILSDAV_API_TOKEN"] = ""
    result = RailsdavCallEventReporter.report(phone: PHONE, status: "legit")
    refute result[:ok]
    refute result[:retryable]
    assert_not_requested :post, URL
  end

  test "503 is a retryable failure" do
    stub_request(:post, URL).to_return(status: 503, body: "boom")
    assert_equal({ ok: false, error: "http_503", retryable: true },
                 RailsdavCallEventReporter.report(phone: PHONE, status: "legit"))
  end

  test "429 is a retryable failure" do
    stub_request(:post, URL).to_return(status: 429, body: "slow down")
    result = RailsdavCallEventReporter.report(phone: PHONE, status: "legit")
    assert_equal "http_429", result[:error]
    assert result[:retryable]
  end

  test "422 is a permanent failure" do
    stub_request(:post, URL).to_return(status: 422, body: { ok: false, error: "invalid_status" }.to_json)
    assert_equal({ ok: false, error: "http_422" },
                 RailsdavCallEventReporter.report(phone: PHONE, status: "legit"))
  end

  test "a timeout is a retryable failure and never raises" do
    stub_request(:post, URL).to_timeout
    result = RailsdavCallEventReporter.report(phone: PHONE, status: "legit")
    refute result[:ok]
    assert result[:error].present?
    assert result[:retryable]
  end

  test "a refused connection is a retryable failure" do
    stub_request(:post, URL).to_raise(Errno::ECONNREFUSED)
    result = RailsdavCallEventReporter.report(phone: PHONE, status: "legit")
    refute result[:ok]
    assert result[:retryable]
  end

  test "caller-derived text is sent as one clean capped line" do
    sent = nil
    stub_request(:post, URL).with { |req| sent = JSON.parse(req.body) }.to_return(status: 200, body: "{}")

    RailsdavCallEventReporter.report(
      phone: PHONE, status: "legit",
      summary: "Riga uno\r\nriga due\t\u0000\u0007 fine #{'x' * 600}",
      caller_name: "Mario\nRossi\u007F #{'n' * 200}",
      caller_organization: "  ACME\u0001 S.p.A.\n"
    )

    assert sent["summary"].start_with?("Riga uno riga due fine xxx")
    assert_equal 500, sent["summary"].length
    assert sent["caller_name"].start_with?("Mario Rossi nnn")
    assert_equal 120, sent["caller_name"].length
    assert_equal "ACME S.p.A.", sent["caller_organization"]
    %w[summary caller_name caller_organization].each do |key|
      refute_match(/[\x00-\x1F\x7F]/, sent[key])
    end
  end

  test "text that is only control characters is omitted" do
    sent = nil
    stub_request(:post, URL).with { |req| sent = JSON.parse(req.body) }.to_return(status: 200, body: "{}")

    RailsdavCallEventReporter.report(phone: PHONE, status: "legit", summary: "\n\u0000\t", caller_name: "\u0007")

    assert_equal %w[phone status], sent.keys.sort
  end
end
