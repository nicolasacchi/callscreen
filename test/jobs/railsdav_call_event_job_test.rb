require "test_helper"

class RailsdavCallEventJobTest < ActiveJob::TestCase
  BASE = "http://railsdav.test:3000"
  URL = "#{BASE}/api/call_events"

  setup do
    @prev_url = ENV["RAILSDAV_API_URL"]
    @prev_token = ENV["RAILSDAV_API_TOKEN"]
    # Created while railsdav is unconfigured so the Call's own status hook
    # stays out of the enqueue assertions below.
    ENV["RAILSDAV_API_URL"] = ""
    @tenant = tenants(:default)
    @call = @tenant.calls.create!(
      call_sid: "rce-1", call_control_id: "rce-1", from_number: "+393331234567", status: :legit,
      ai_classification: { "label" => "legit", "summary" => "Chiede un preventivo per la caldaia.",
                           "caller_name" => "Mario Rossi", "caller_org" => "Idraulica Rossi" }
    )
    ENV["RAILSDAV_API_URL"] = BASE
    ENV["RAILSDAV_API_TOKEN"] = "tok"
  end

  teardown do
    ENV["RAILSDAV_API_URL"] = @prev_url
    ENV["RAILSDAV_API_TOKEN"] = @prev_token
  end

  test "maybe_enqueue enqueues a legit call when railsdav is configured" do
    assert_enqueued_with(job: RailsdavCallEventJob, args: [ @call.id ]) do
      RailsdavCallEventJob.maybe_enqueue(@call)
    end
  end

  test "a tenant with no railsdav username never reports into the pinned default user's book" do
    other = tenants(:other)
    other.update_columns(railsdav_username: nil)
    call = other.calls.create!(call_sid: "rce-2", call_control_id: "rce-2",
                               from_number: "+393331234568", status: :screening)
    call.update_columns(status: Call.statuses[:legit])

    assert_no_enqueued_jobs only: RailsdavCallEventJob do
      RailsdavCallEventJob.maybe_enqueue(call)
    end

    RailsdavCallEventJob.perform_now(call.id)
    assert_not_requested :post, URL
  end

  test "the default tenant may rely on railsdav's pinned user" do
    @tenant.update_columns(railsdav_username: nil)

    assert_enqueued_jobs 1, only: RailsdavCallEventJob do
      RailsdavCallEventJob.maybe_enqueue(@call)
    end
  end

  test "maybe_enqueue enqueues every reportable terminal status" do
    %i[uncertain unknown voicemail completed].each do |status|
      @call.update_columns(status: status)
      assert_enqueued_jobs 1, only: RailsdavCallEventJob do
        RailsdavCallEventJob.maybe_enqueue(@call)
      end
    end
  end

  test "maybe_enqueue never reports a spam call" do
    @call.update_columns(status: :spam)
    assert_no_enqueued_jobs only: RailsdavCallEventJob do
      RailsdavCallEventJob.maybe_enqueue(@call)
    end
  end

  test "a call the operator marks spam after it was reported is reported again, so railsdav can remove the caller" do
    assert_enqueued_with(job: RailsdavCallEventJob, args: [ @call.id ]) do
      @call.update!(status: :spam)
    end
  end

  test "a call the classifier rates spam straight from screening is not reported" do
    @call.update_columns(status: Call.statuses[:screening])
    assert_no_enqueued_jobs only: RailsdavCallEventJob do
      @call.reload.update!(status: :spam)
    end
  end

  test "maybe_enqueue ignores calls that have not finished" do
    %i[initiated screening recording failed].each do |status|
      @call.update_columns(status: status)
      assert_no_enqueued_jobs only: RailsdavCallEventJob do
        RailsdavCallEventJob.maybe_enqueue(@call)
      end
    end
  end

  test "maybe_enqueue is a no-op for a blank or non-E.164 caller" do
    [ "", "anonymous", "+1" ].each do |from|
      @call.update_columns(from_number: from)
      assert_no_enqueued_jobs only: RailsdavCallEventJob do
        RailsdavCallEventJob.maybe_enqueue(@call)
      end
    end
  end

  test "maybe_enqueue is a no-op when RAILSDAV_API_URL is unset" do
    ENV.delete("RAILSDAV_API_URL")
    assert_no_enqueued_jobs only: RailsdavCallEventJob do
      RailsdavCallEventJob.maybe_enqueue(@call)
    end
  end

  test "perform reports the call with its tenant, summary and declared identity" do
    sent = nil
    stub_request(:post, URL)
      .with(headers: { "Authorization" => "Bearer tok" }) { |req| sent = JSON.parse(req.body) }
      .to_return(status: 200, body: { ok: true, action: "captured" }.to_json)

    assert_no_difference -> { AuditLog.count } do
      RailsdavCallEventJob.new.perform(@call.id)
    end

    assert_equal({
      "phone" => "+393331234567", "status" => "legit", "username" => "default", "call_id" => "rce-1",
      "summary" => "Chiede un preventivo per la caldaia.", "caller_name" => "Mario Rossi",
      "caller_organization" => "Idraulica Rossi", "occurred_at" => @call.created_at.iso8601,
      "call_url" => "#{ENV["APP_DOMAIN"]}/admin/calls/#{@call.id}"
    }, sent)
  end

  test "a saved contact's call is reported once per finished status, not on every save" do
    @call.update_columns(status: Call.statuses[:screening], contact_id: contacts(:vip).id,
                         external_lookup_meta: { "policy" => "allow", "contact_id" => 5, "via" => "own" })
    call = Call.find(@call.id)

    %i[legit uncertain unknown voicemail completed].each do |status|
      assert_enqueued_jobs 1, only: RailsdavCallEventJob do
        call.update!(status: status)
        call.update!(flow_state: "done", duration_seconds: call.duration_seconds.to_i + 1)
      end
    end
  end

  test "perform reports a call that has no AI classification" do
    @call.update_columns(status: :completed, ai_classification: nil)
    sent = nil
    stub_request(:post, URL).with { |req| sent = JSON.parse(req.body) }
      .to_return(status: 200, body: { ok: true, action: "known" }.to_json)

    RailsdavCallEventJob.new.perform(@call.id)

    assert_equal "completed", sent["status"]
    assert_equal "rce-1", sent["call_id"]
    assert_empty sent.keys & %w[summary caller_name caller_organization]
  end

  test "perform reports spam when the call has become spam since it was enqueued" do
    stub_request(:post, URL).to_return(status: 200, body: { ok: true, action: "removed" }.to_json,
                                       headers: { "Content-Type" => "application/json" })
    @call.update_columns(status: :spam)

    RailsdavCallEventJob.new.perform(@call.id)

    assert_requested(:post, URL) { |req| JSON.parse(req.body)["status"] == "spam" }
  end

  test "perform sends nothing for a call that is not finished" do
    @call.update_columns(status: Call.statuses[:screening])
    RailsdavCallEventJob.new.perform(@call.id)
    assert_not_requested :post, URL
  end

  test "perform raises for retry on a retryable failure" do
    stub_request(:post, URL).to_return(status: 503, body: "boom")
    assert_raises(RailsdavCallEventJob::DeliveryError) { RailsdavCallEventJob.new.perform(@call.id) }
  end

  test "a retryable failure re-enqueues the job" do
    stub_request(:post, URL).to_timeout
    assert_enqueued_jobs 1, only: RailsdavCallEventJob do
      RailsdavCallEventJob.perform_now(@call.id)
    end
  end

  test "a 422 is logged and dropped without a retry" do
    stub_request(:post, URL).to_return(status: 422, body: { ok: false, error: "invalid_phone" }.to_json)
    assert_no_enqueued_jobs only: RailsdavCallEventJob do
      RailsdavCallEventJob.perform_now(@call.id)
    end
    assert_requested :post, URL, times: 1
  end
end
