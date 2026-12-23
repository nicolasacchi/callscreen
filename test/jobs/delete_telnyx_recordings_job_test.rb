require "test_helper"

class DeleteTelnyxRecordingsJobTest < ActiveJob::TestCase
  URL  = "https://api.telnyx.com/v2/recordings".freeze
  CCID = "v3:gone".freeze

  test "deletes every recording of the call, and no other that the list may contain" do
    stub_list([ { id: "ours", call_control_id: CCID }, { id: "whole-call", call_control_id: CCID },
                { id: "someone-else", call_control_id: "v3:other" } ])
    ours  = stub_request(:delete, "#{URL}/ours").to_return(status: 200, body: "{}")
    whole = stub_request(:delete, "#{URL}/whole-call").to_return(status: 404, body: "{}")

    assert_no_enqueued_jobs { DeleteTelnyxRecordingsJob.perform_now(CCID) }

    assert_requested ours
    assert_requested whole
    assert_not_requested :delete, "#{URL}/someone-else"
  end

  test "tries again when Telnyx does not answer or refuses one of the recordings" do
    stub_request(:get, URL).with(query: hash_including({})).to_timeout
    assert_enqueued_with(job: DeleteTelnyxRecordingsJob, args: [ CCID ]) { DeleteTelnyxRecordingsJob.perform_now(CCID) }

    stub_list([ { id: "stuck", call_control_id: CCID }, { id: "fine", call_control_id: CCID } ])
    stub_request(:delete, "#{URL}/stuck").to_return(status: 503)
    fine = stub_request(:delete, "#{URL}/fine").to_return(status: 200, body: "{}")
    assert_enqueued_jobs 1, only: DeleteTelnyxRecordingsJob do
      DeleteTelnyxRecordingsJob.perform_now(CCID)
    end
    assert_requested fine
  end

  test "removes a file that a late download put back, whatever Telnyx says" do
    path = StoragePaths::RECORDINGS.join("#{CCID}.wav")
    File.binwrite(path, "RIFF")
    stub_request(:get, URL).with(query: hash_including({})).to_timeout
    DeleteTelnyxRecordingsJob.perform_now(CCID)
    refute path.exist?
  ensure
    FileUtils.rm_f(path)
  end

  private

  def stub_list(recordings)
    stub_request(:get, URL).with(query: { filter: { call_control_id: CCID }, page: { size: 250 } })
                           .to_return(status: 200, body: { data: recordings }.to_json)
  end
end
