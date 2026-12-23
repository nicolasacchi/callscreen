require "test_helper"

class CallEraserTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  CCID = "v3:erase-me".freeze

  setup do
    @tenant  = tenants(:default)
    @contact = contacts(:regular)
    @path    = StoragePaths::RECORDINGS.join("#{CCID}.wav")
    File.binwrite(@path, "RIFF")
    @call = @tenant.calls.create!(
      call_sid: CCID, call_control_id: CCID, from_number: @contact.phone, contact: @contact,
      status: :legit, flow_state: "done", recording_local_path: @path.to_s,
      recording_url: "https://s3.amazonaws.com/telephony-recorder/abc.wav",
      screening_transcript: "Chiamo per la caldaia", telnyx_cost_usd: 0.0123, moonshot_cost_usd: 0.0004
    )
    @env = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
  end

  teardown do
    FileUtils.rm_f(@path)
    ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = @env
  end

  test "takes the audio, the row and the classifier's example, and leaves an audit row that names nobody" do
    AuditLog.record(action: "mark_legit", subject: @call, tenant: @tenant, from: @call.from_number)
    AuditLog.record(action: "keep_call", subject: @call, tenant: @tenant, from: @call.from_number)
    assert_equal [ "Chiamo per la caldaia" ], examples

    assert CallEraser.call(@call, actor: @tenant)

    refute Call.exists?(@call.id)
    refute @path.exist?
    assert_empty examples
    logs = AuditLog.where(subject_type: "Call", subject_id: @call.id)
    assert_equal %w[delete_call keep_call], logs.pluck(:action).sort
    assert_equal @tenant.id, logs.find_by!(action: "delete_call").actor_id
    refute_includes logs.map { |log| log.metadata.to_json }.join, @call.from_number.delete("+")
  end

  test "a number's own choice outlives the call" do
    decision = AuditLog.record(action: "set_call_policy", subject: @contact, tenant: @tenant, policy: "allow", from: @contact.phone)
    CallEraser.call(@call, actor: @tenant)
    assert_equal({ "policy" => "allow", "from" => @contact.phone }, decision.reload.metadata)
  end

  test "a call that is still going on, or whose verdict is on the way, stays" do
    [ { flow_state: "bridged", status: :legit }, { flow_state: "recording", status: :recording },
      { flow_state: "done", status: :screening } ].each do |state|
      @call.update_columns(flow_state: state[:flow_state], status: Call.statuses[state[:status]])
      assert_no_difference -> { AuditLog.count } do
        assert_no_enqueued_jobs { refute CallEraser.call(@call, actor: @tenant) }
      end
      assert Call.exists?(@call.id)
      assert @path.exist?
    end
  end

  test "notices that the call has moved on since the page was loaded" do
    stale = Call.find(@call.id)
    @call.update_columns(flow_state: "bridged")
    refute CallEraser.call(stale, actor: @tenant)
    assert Call.exists?(@call.id)
  end

  test "a call that lost its last event days ago can be deleted" do
    @call.update_columns(flow_state: "bridged", created_at: 2.days.ago)
    assert CallEraser.call(@call, actor: @tenant)
  end

  test "asks Telnyx and the address book app to delete their copies" do
    configure_railsdav
    freeze_time
    CallEraser.call(@call, actor: @tenant)
    assert_enqueued_with(job: DeleteTelnyxRecordingsJob, args: [ CCID ], at: 2.minutes.from_now)
    assert_enqueued_with(job: DeleteRailsdavCallJob, args: [ CCID, "default" ], at: 2.minutes.from_now)
  end

  test "a crash right after the row is gone leaves no copy behind" do
    configure_railsdav
    copies = stub_copies
    @call.define_singleton_method(:recording_local_path) { raise "killed" }
    assert_raises(RuntimeError) { CallEraser.call(@call, actor: @tenant) }
    refute Call.exists?(@call.id)

    perform_enqueued_jobs
    copies.each { |request| assert_requested request }
    refute @path.exist?
  end

  test "a crash before the row is gone deletes nothing, and the owner can try again" do
    configure_railsdav
    copies = stub_copies
    @call.define_singleton_method(:destroy!) { raise "killed" }
    assert_raises(RuntimeError) { CallEraser.call(@call, actor: @tenant) }

    perform_enqueued_jobs
    copies.each { |request| assert_not_requested request }
    assert Call.exists?(@call.id)
    assert @path.exist?

    assert CallEraser.call(Call.find(@call.id), actor: @tenant)
    perform_enqueued_jobs
    copies.each { |request| assert_requested request }
  end

  test "a withheld call was never in the address book app" do
    configure_railsdav
    @call.update_columns(from_number: "anonymous")
    CallEraser.call(@call, actor: @tenant)
    assert_no_enqueued_jobs only: DeleteRailsdavCallJob
  end

  test "deletes nothing outside the recordings folder" do
    outside = StoragePaths::ROOT.join("outside.wav")
    File.binwrite(outside, "x")
    CallEraser.delete_audio("../outside")
    assert outside.exist?
  ensure
    FileUtils.rm_f(outside)
  end

  private

  def examples
    ClassifierFeedback.for(tenant: @tenant, contact: nil).examples.map { |example| example[:transcript] }
  end

  # What the two jobs ask the other side to do.
  def stub_copies
    recordings = "https://api.telnyx.com/v2/recordings"
    stub_request(:get, recordings).with(query: hash_including({}))
                                  .to_return(status: 200, body: { data: [ { id: "copy", call_control_id: CCID } ] }.to_json)
    [ stub_request(:delete, "#{recordings}/copy").to_return(status: 200, body: "{}"),
      stub_request(:delete, "http://railsdav.test:3000/api/call_events").to_return(status: 200, body: { ok: true }.to_json) ]
  end

  def configure_railsdav
    ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
  end
end
