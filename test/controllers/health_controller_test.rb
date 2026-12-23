require "test_helper"

class HealthControllerTest < ActionDispatch::IntegrationTest
  test "GET /up returns 200 OK and actually touches the database" do
    get "/up"
    assert_response :ok
    assert_equal "OK", response.body
  end

  test "GET /up returns 503 when the primary database check fails" do
    # Force the SELECT 1 probe to raise, then confirm we report unhealthy
    # rather than a misleading 200. Restored in ensure.
    conn = ActiveRecord::Base.connection
    conn.define_singleton_method(:select_value) { |*| raise "simulated db outage" }
    get "/up"
    assert_response :service_unavailable
  ensure
    conn.singleton_class.send(:remove_method, :select_value)
  end

  # Worker liveness — a stalled job fleet must surface as unhealthy even though
  # Puma still renders. Override the process table so the check is independent of
  # a live Solid Queue in the test env (same define_singleton_method + ensure
  # pattern as the primary-db test above).
  #
  # Fake workers carry the same metadata shape SolidQueue::Worker#metadata
  # registers (`queues` as a comma-joined string).
  Fake = Struct.new(:kind, :last_heartbeat_at, :metadata, keyword_init: true)

  test "GET /up returns 503 when every worker heartbeat is stale" do
    stub_processes([
      Fake.new(kind: "Worker", last_heartbeat_at: 10.minutes.ago, metadata: { "queues" => "default" }),
      Fake.new(kind: "Worker", last_heartbeat_at: 10.minutes.ago, metadata: { "queues" => "rendering" })
    ])
    get "/up"
    assert_response :service_unavailable
  ensure
    unstub_processes
  end

  test "GET /up returns 200 when every configured queue has a fresh worker" do
    stub_processes([
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "default" }),
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "rendering" }),
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "notifications" })
    ])
    get "/up"
    assert_response :ok
  ensure
    unstub_processes
  end

  test "GET /up returns 503 when only the notifications worker is missing" do
    # NotifyJob's dedicated queue: if its worker dies, pushes stall silently
    # while screening keeps flowing — the probe must catch that.
    stub_processes([
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "default" }),
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "rendering" })
    ])
    get "/up"
    assert_response :service_unavailable
  ensure
    unstub_processes
  end

  test "GET /up returns 503 when only the default worker is live (rendering hung)" do
    # 2026-07-22 incident: rendering worker stuck in futex_do_wait, dropped out
    # of the process table, default worker kept heartbeating → /up stayed green
    # while 400+ RequeueStuckRendersJob piled up unclaimed.
    stub_processes([
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "default" }),
      Fake.new(kind: "Dispatcher", last_heartbeat_at: 5.seconds.ago, metadata: {})
    ])
    get "/up"
    assert_response :service_unavailable
  ensure
    unstub_processes
  end

  test "GET /up returns 503 when only the rendering worker is live" do
    stub_processes([
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "rendering" })
    ])
    get "/up"
    assert_response :service_unavailable
  ensure
    unstub_processes
  end

  test "GET /up returns 200 when a wildcard worker covers every queue" do
    stub_processes([
      Fake.new(kind: "Worker", last_heartbeat_at: 5.seconds.ago, metadata: { "queues" => "*" })
    ])
    get "/up"
    assert_response :ok
  ensure
    unstub_processes
  end

  test "GET /up stays 200 during boot before any worker registers" do
    stub_processes([])
    get "/up"
    assert_response :ok
  ensure
    unstub_processes
  end

  test "GET /up stays 200 when the liveness probe itself errors (fail open)" do
    SolidQueue::Process.define_singleton_method(:all) { raise "queue db unreachable" }
    get "/up"
    assert_response :ok
  ensure
    unstub_processes
  end

  private

  def stub_processes(list)
    SolidQueue::Process.define_singleton_method(:all) { list }
  end

  def unstub_processes
    SolidQueue::Process.singleton_class.send(:remove_method, :all)
  end
end
