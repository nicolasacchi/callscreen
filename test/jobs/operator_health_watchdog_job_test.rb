require "test_helper"

class OperatorHealthWatchdogJobTest < ActiveJob::TestCase
  setup do
    @tenant = tenants(:default)
    @url = ENV["NTFY_URL"]
    NtfyNotifier.reset_failure_count!
    @tenant.update_columns(admin_locale: "it")
    stub_credit(20)
    # Start from a clean slate so fixtures can't make "healthy" flaky.
    Phrase.where(render_status: "failed").update_all(render_status: "rendered")
  end

  test "no push when everything is healthy" do
    OperatorHealthWatchdogJob.new.perform
    assert_not_requested :post, /./
  end

  test "pushes a digest to the operator ntfy when calls have failed" do
    @tenant.calls.create!(call_sid: "hw-1", call_control_id: "hw-1",
                          from_number: "+390000000001", status: :failed)
    stub_request(:post, @url).to_return(status: 200)

    OperatorHealthWatchdogJob.new.perform

    assert_requested :post, @url do |req|
      req.headers["Title"].to_s.include?("1 problema") && req.body.include?("Chiamate fallite")
    end
  end

  test "ignores failures older than the window" do
    old = @tenant.calls.create!(call_sid: "hw-2", call_control_id: "hw-2",
                                from_number: "+390000000002", status: :failed)
    old.update_columns(updated_at: 3.hours.ago)
    OperatorHealthWatchdogJob.new.perform
    assert_not_requested :post, /./
  end

  test "reports a failed re-render of a phrase that stays in use, for an hour" do
    phrase = phrases(:informal_tu)
    phrase.update_columns(updated_at: 1.day.ago)
    PhraseRenderJob.record_failure(phrase.id, RuntimeError.new("no TTS"))
    assert_equal "rendered", phrase.reload.render_status
    push = stub_request(:post, @url).with { |req| req.body.include?("Render falliti (ultima ora): 1") }.to_return(status: 200)

    OperatorHealthWatchdogJob.new.perform
    assert_requested push, times: 1

    travel(2.hours) { OperatorHealthWatchdogJob.new.perform }
    assert_requested push, times: 1
  end

  test "a greeting that is only doubtful is in use, not a failed render" do
    phrases(:informal_tu).update_columns(last_render_error: GreetingWarning.message([ "cb_it/natural" ]),
                                         updated_at: Time.current)

    OperatorHealthWatchdogJob.new.perform
    assert_not_requested :post, /./
  end

  test "skips a backlog-drain run so a recovered stall can't flood the operator" do
    # A run enqueued long before it executes is one of the hourly jobs that piled
    # up while the worker was wedged, all draining at once. Even with a real
    # problem to report, it must NOT push — otherwise every backlogged hour fires
    # its own ntfy (the exact flood this guard removes).
    @tenant.calls.create!(call_sid: "hw-3", call_control_id: "hw-3",
                          from_number: "+390000000003", status: :failed)
    job = OperatorHealthWatchdogJob.new
    job.enqueued_at = 2.hours.ago
    job.perform
    assert_not_requested :post, /./
  end

  test "a run enqueued just now still pushes" do
    @tenant.calls.create!(call_sid: "hw-4", call_control_id: "hw-4",
                          from_number: "+390000000004", status: :failed)
    stub_request(:post, @url).to_return(status: 200)
    job = OperatorHealthWatchdogJob.new
    job.enqueued_at = 5.seconds.ago
    job.perform
    assert_requested :post, @url
  end

  # NB: the Solid Queue dead set and ready executions live in a separate queue
  # DB not present in the test connection (solid_queue_dead_count and
  # solid_queue_stale_ready_count are guarded + rescue to 0), so those counts
  # can't be exercised here — they mirror the failed_calls window above and are
  # verified against the live queue DB on deploy.

  test "alerts when railsdav is configured but unreachable" do
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
    stub_request(:get, "http://railsdav.test:3000/api/health").to_timeout
    stub_request(:post, @url).to_return(status: 200)

    OperatorHealthWatchdogJob.new.perform

    assert_requested(:post, @url) { |req| req.body.include?("Railsdav non raggiungibile") }
  ensure
    ENV["RAILSDAV_API_URL"] = ""
    ENV["RAILSDAV_API_TOKEN"] = ""
  end

  test "no alert when railsdav is reachable" do
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
    stub_request(:get, "http://railsdav.test:3000/api/health").to_return(status: 200, body: "{}")

    OperatorHealthWatchdogJob.new.perform

    assert_not_requested :post, /./
  ensure
    ENV["RAILSDAV_API_URL"] = ""
    ENV["RAILSDAV_API_TOKEN"] = ""
  end

  test "does not probe railsdav (no false alert) when it is not configured" do
    ENV["RAILSDAV_API_URL"] = ""
    OperatorHealthWatchdogJob.new.perform
    assert_not_requested :get, /api\/health/
    assert_not_requested :post, /./
  end

  test "reports three screened calls in a row without a verdict, with the reason, once a day" do
    push = stub_push("L'AI non ha classificato", "HTTP 404")
    3.times { |i| screened_call(at: (i + 1).minutes.ago, error: "HTTP 404") }

    2.times { OperatorHealthWatchdogJob.new.perform }
    assert_requested push, times: 1

    travel(25.hours) { OperatorHealthWatchdogJob.new.perform }
    assert_requested push, times: 2
  end

  test "a verdict among the last three screened calls means the classifier works" do
    3.times { |i| screened_call(at: (i + 2).minutes.ago, error: "HTTP 404") }
    screened_call(at: 1.minute.ago)

    OperatorHealthWatchdogJob.new.perform
    assert_not_requested :post, /./
  end

  test "classifier failures of more than a week ago are not reported" do
    3.times { |i| screened_call(at: 8.days.ago - i.minutes, error: "HTTP 404") }

    OperatorHealthWatchdogJob.new.perform
    assert_not_requested :post, /./
  end

  test "a new classifier outage is reported at once, even within a day of the last" do
    push = stub_push("L'AI non ha classificato")
    3.times { |i| screened_call(at: (i + 10).minutes.ago, error: "HTTP 404") }
    OperatorHealthWatchdogJob.new.perform

    screened_call(at: 5.minutes.ago)
    OperatorHealthWatchdogJob.new.perform
    assert_requested push, times: 1

    3.times { |i| screened_call(at: (i + 1).minutes.ago, error: "HTTP 503") }
    OperatorHealthWatchdogJob.new.perform
    assert_requested push, times: 2
  end

  test "a report that could not be delivered is tried again in the next run" do
    push = stub_request(:post, @url).to_return({ status: 503 }, { status: 200 })
    3.times { |i| screened_call(at: (i + 1).minutes.ago, error: "HTTP 404") }

    3.times { OperatorHealthWatchdogJob.new.perform }
    assert_requested push, times: 2
  end

  test "reminds of a failed canary the day after its own push" do
    stub_request(:post, SpamClassifier::ENDPOINT).to_return(status: 404, body: "{}")
    stub_request(:post, @url).to_return(status: 200)
    ClassifierCanaryJob.perform_now
    reminder = stub_push("prova giornaliera dell'AI", "HTTP 404")

    OperatorHealthWatchdogJob.new.perform
    assert_not_requested reminder

    travel(25.hours) { 2.times { OperatorHealthWatchdogJob.new.perform } }
    assert_requested reminder, times: 1
  end

  test "reports a nearly empty OpenRouter credit once a week" do
    stub_credit(0.49)
    push = stub_push("Credito OpenRouter quasi finito: 0,49 $")

    2.times { OperatorHealthWatchdogJob.new.perform }
    travel(6.days) { OperatorHealthWatchdogJob.new.perform }
    assert_requested push, times: 1

    travel(8.days) { OperatorHealthWatchdogJob.new.perform }
    assert_requested push, times: 2
  end

  test "enough credit, or a balance that cannot be read, is not an alert" do
    stub_credit(0.5)
    OperatorHealthWatchdogJob.new.perform

    stub_request(:get, OpenRouterCredit::ENDPOINT).to_timeout
    OperatorHealthWatchdogJob.new.perform

    assert_not_requested :post, /./
  end

  test "speaks the language of the default owner" do
    @tenant.update_columns(admin_locale: "en")
    stub_credit(0.1)
    push = stub_push("OpenRouter credit is almost used up: $0.10")

    OperatorHealthWatchdogJob.new.perform
    assert_requested push, times: 1
  end

  private

  def stub_push(*texts)
    stub_request(:post, @url).with { |req| texts.all? { |text| req.body.include?(text) } }.to_return(status: 200)
  end

  def stub_credit(usd)
    stub_request(:get, OpenRouterCredit::ENDPOINT)
      .to_return(status: 200, body: { data: { total_credits: usd, total_usage: 0 } }.to_json)
  end

  def screened_call(at:, error: nil)
    id = "hw-ai-#{SecureRandom.hex(6)}"
    verdict = error ? { "classification" => "uncertain", "confidence" => 0.0, "reason" => error, "error" => true } :
                      { "classification" => "legit", "confidence" => 0.9, "reason" => "ok" }
    @tenant.calls.create!(call_sid: id, call_control_id: id, from_number: "+390000000009", created_at: at,
                          status: error ? :uncertain : :legit,
                          ai_classification: verdict, ai_classification_source: "llm")
  end
end
