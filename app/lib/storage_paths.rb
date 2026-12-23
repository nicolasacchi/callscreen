# Where caller audio and voice samples live on disk.
#
# In production `storage/` is a bind-mounted volume holding real recordings.
# The test suite creates, sweeps and deletes files in these directories
# (CleanupRecordingsJob removes every WAV no Call row references), so in the
# test env they resolve under tmp/ — a test run must never be able to reach
# real audio, whichever checkout it runs in. Greeting audio has the same
# guard in GreetingsStorage.
module StoragePaths
  ROOT = Rails.env.test? ? Rails.root.join("tmp", "test_storage") : Rails.root.join("storage")
  RECORDINGS = ROOT.join("recordings")
  VOICE_SAMPLES = ROOT.join("voice_samples")
end
