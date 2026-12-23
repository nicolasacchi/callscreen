require "test_helper"

class ClassifierCanaryJobTest < ActiveJob::TestCase
  setup do
    tenants(:default).update_columns(admin_locale: "it")
    NtfyNotifier.reset_failure_count!
    @push = stub_request(:post, ENV["NTFY_URL"]).to_return(status: 200)
  end

  test "right verdicts leave no failure and push nothing" do
    stub_verdicts(courier: "legit", sales: "spam")

    ClassifierCanaryJob.perform_now

    assert_nil ClassifierCanaryJob.last_failure
    assert_not_requested @push
  end

  test "an outage is remembered and pushed once, with the reason" do
    stub_request(:post, SpamClassifier::ENDPOINT).to_return(status: 404, body: "{}")

    2.times { ClassifierCanaryJob.perform_now }

    assert_equal "HTTP 404", ClassifierCanaryJob.last_failure
    assert_requested(:post, ENV["NTFY_URL"], times: 1) { |req| req.body.include?("Motivo: HTTP 404") }
  end

  test "wrong verdicts on both sentences are a failure" do
    stub_verdicts(courier: "spam", sales: "legit")

    ClassifierCanaryJob.perform_now

    assert_equal "risposta sbagliata", ClassifierCanaryJob.last_failure
    assert_requested @push, times: 1
  end

  test "one wrong verdict is not an outage" do
    stub_verdicts(courier: "uncertain", sales: "spam")

    ClassifierCanaryJob.perform_now

    assert_nil ClassifierCanaryJob.last_failure
    assert_not_requested @push
  end

  test "a success clears the failure, so the next outage is pushed again" do
    stub_request(:post, SpamClassifier::ENDPOINT).to_return(status: 404, body: "{}")
    ClassifierCanaryJob.perform_now

    stub_verdicts(courier: "legit", sales: "spam")
    ClassifierCanaryJob.perform_now
    assert_nil ClassifierCanaryJob.last_failure

    stub_request(:post, SpamClassifier::ENDPOINT).to_return(status: 503, body: "{}")
    ClassifierCanaryJob.perform_now
    assert_requested @push, times: 2
  end

  private

  def stub_verdicts(courier:, sales:)
    stub_request(:post, SpamClassifier::ENDPOINT).to_return do |request|
      asked = JSON.parse(request.body)["messages"].last["content"]
      verdict = { classification: asked.include?("corriere") ? courier : sales, confidence: 0.9, reason: "ok" }
      { status: 200, body: { choices: [ { message: { content: verdict.to_json } } ] }.to_json }
    end
  end
end
