# Rendered audio for tests: a file that holds the words it says, and a Whisper
# that reads them back.
module GreetingAudioHelper
  WHISPER_URL = "#{ENV['WHISPER_API_URL']}/v1/audio/transcriptions".freeze

  def self.audio(words)
    "GREETING[#{words}]".b
  end

  def stub_whisper
    stub_request(:post, WHISPER_URL).to_return do |request|
      words = request.body.to_s.b[/GREETING\[(.*?)\]/m, 1].force_encoding("UTF-8")
      { status: 200, body: { text: words }.to_json }
    end
  end

  def put_audio(path, words)
    FileUtils.mkdir_p(path.dirname)
    File.binwrite(path, GreetingAudioHelper.audio(words))
  end

  # The job as the queue runs it again after a failure.
  def retry_of(job)
    ActiveJob::Base.deserialize(JSON.parse(job.serialize.to_json))
  end

  def assert_says(words, path)
    assert_equal GreetingAudioHelper.audio(words), File.binread(path)
  end
end
