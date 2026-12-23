require "test_helper"

class DeleteRailsdavCallJobTest < ActiveJob::TestCase
  URL = "http://railsdav.test:3000/api/call_events".freeze

  setup do
    @env = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
    ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
  end

  teardown { ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = @env }

  test "names the call and its owner, as they were reported" do
    long = "v3:#{"a" * 120}"
    request = stub_request(:delete, URL)
              .with(headers: { "Authorization" => "Bearer tok" }, body: { call_id: long.first(100), username: "default" }.to_json)
              .to_return(status: 200, body: { ok: true, action: "removed" }.to_json)
    assert_no_enqueued_jobs { DeleteRailsdavCallJob.perform_now(long, "default") }
    assert_requested request
  end

  test "tries again when the address book app does not answer" do
    stub_request(:delete, URL).to_timeout
    assert_enqueued_with(job: DeleteRailsdavCallJob, args: [ "v3:gone", nil ]) { DeleteRailsdavCallJob.perform_now("v3:gone", nil) }
    stub_request(:delete, URL).to_return(status: 503)
    assert_enqueued_jobs(1) { DeleteRailsdavCallJob.perform_now("v3:gone", nil) }
  end

  test "an address book app that was down for a day still loses its copy" do
    stub_request(:delete, URL).to_timeout
    back_up = 1.day.from_now
    DeleteRailsdavCallJob.perform_later("v3:gone", nil)
    while Time.current < back_up
      assert_enqueued_jobs 1, only: DeleteRailsdavCallJob
      run_next
    end
    WebMock.reset_executed_requests!
    request = stub_request(:delete, URL).to_return(status: 200, body: { ok: true, action: "removed" }.to_json)
    run_next
    assert_requested request, times: 1
    assert_no_enqueued_jobs
  end

  private

  def run_next
    due = enqueued_jobs.sole[:at]
    travel_to(Time.zone.at(due.to_f)) if due
    perform_enqueued_jobs
  end
end
