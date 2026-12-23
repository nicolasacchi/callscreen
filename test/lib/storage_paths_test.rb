require "test_helper"

class StoragePathsTest < ActiveSupport::TestCase
  # In a deployed checkout storage/ is a bind-mounted volume of real recordings.
  # CleanupRecordingsJob and the voice-sample tests delete files under these
  # roots, so the suite must not be able to resolve any of them into storage/.
  test "no audio root resolves under the real storage directory in the test env" do
    real_storage = Rails.root.join("storage").to_s + "/"

    [ StoragePaths::ROOT, StoragePaths::RECORDINGS, StoragePaths::VOICE_SAMPLES, GreetingsStorage::ROOT ].each do |root|
      refute root.to_s.start_with?(real_storage), "#{root} points into real storage"
      assert root.to_s.start_with?(Rails.root.join("tmp").to_s + "/"), "#{root} is not under tmp/"
    end
  end

  test "the code that reads and deletes audio uses those roots" do
    assert_equal StoragePaths::RECORDINGS, RecordingDownloader::RECORDINGS_DIR
    assert_equal StoragePaths::RECORDINGS, RecordingsController::RECORDINGS_ROOT
    assert_equal StoragePaths::VOICE_SAMPLES, Admin::VoiceSamplesController::SAMPLE_DIR
  end
end
