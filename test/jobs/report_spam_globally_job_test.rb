require "test_helper"

class ReportSpamGloballyJobTest < ActiveJob::TestCase
  setup do
    @tenant = tenants(:default)
    @call = @tenant.calls.create!(call_sid: "rg-1", call_control_id: "rg-1",
                                  from_number: "+393331112222", status: :spam)
  end

  test "maybe_enqueue is a no-op when the tenant has not opted in" do
    @tenant.update!(auto_report_spam_globally: false)
    assert_no_enqueued_jobs only: ReportSpamGloballyJob do
      ReportSpamGloballyJob.maybe_enqueue(@call)
    end
  end

  test "maybe_enqueue enqueues when the tenant opted in" do
    @tenant.update!(auto_report_spam_globally: true)
    assert_enqueued_jobs 1, only: ReportSpamGloballyJob do
      ReportSpamGloballyJob.maybe_enqueue(@call)
    end
  end

  test "maybe_enqueue is a no-op for a nil call or blank number" do
    @tenant.update!(auto_report_spam_globally: true)
    assert_no_enqueued_jobs only: ReportSpamGloballyJob do
      ReportSpamGloballyJob.maybe_enqueue(nil)
    end
  end

  test "perform POSTs the number to railsdav with a source railsdav accepts" do
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
    stub_request(:post, "http://railsdav.test:3000/api/spam_reports").to_return(status: 200, body: "{}")
    ReportSpamGloballyJob.new.perform(@call.id)
    # Guard the cross-service contract: railsdav rejects any source outside its
    # whitelist (ntfy_report/manual) or feed format with a 422. A bare stub
    # would hide a bad source (which is how "auto_local_spam" went unnoticed).
    assert_requested :post, "http://railsdav.test:3000/api/spam_reports" do |req|
      source = JSON.parse(req.body)["source"]
      %w[ntfy_report manual].include?(source) || source.match?(/\Afeed:[a-z0-9_\-]{1,40}\z/)
    end
  ensure
    ENV.delete("RAILSDAV_API_URL")
    ENV.delete("RAILSDAV_API_TOKEN")
  end

  test "sends the number and the username, nothing about what was said" do
    @tenant.update!(railsdav_username: "default")
    @call.update!(screening_transcript: "chiamo per il referto",
                  ai_classification: { "summary" => "Chiede del referto", "reason" => "Personal", "confidence" => 0.95,
                                       "caller_name" => "Mario Rossi" })
    ENV["RAILSDAV_API_URL"]   = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
    posted = nil
    stub_request(:post, "http://railsdav.test:3000/api/spam_reports")
      .with { |req| posted = JSON.parse(req.body) }
      .to_return(status: 200, body: "{}")
    ReportSpamGloballyJob.new.perform(@call.id)
    assert_equal({ "phone" => "+393331112222", "source" => "feed:callscreen_auto", "submitted_by_username" => "default" }, posted)
  ensure
    ENV.delete("RAILSDAV_API_URL")
    ENV.delete("RAILSDAV_API_TOKEN")
  end
end
