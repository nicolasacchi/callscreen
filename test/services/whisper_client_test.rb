require "test_helper"

class WhisperClientTest < ActiveSupport::TestCase
  setup do
    @path = Rails.root.join("tmp", "whisper_client_test.wav")
    File.binwrite(@path, "RIFFdummy")
    @url = "#{ENV['WHISPER_API_URL']}/v1/audio/transcriptions"
  end

  teardown { FileUtils.rm_f(@path) }

  test "returns transcript text on success" do
    stub_request(:post, @url).to_return(status: 200, body: { text: "ciao" }.to_json)
    assert_equal "ciao", WhisperClient.new(@path, language: "it").transcribe
  end

  test "returns empty string when the caller said nothing (successful empty transcription)" do
    stub_request(:post, @url).to_return(status: 200, body: { text: "" }.to_json)
    assert_equal "", WhisperClient.new(@path).transcribe
  end

  test "raises TransportError on a 5xx so the job retries instead of misclassifying" do
    stub_request(:post, @url).to_return(status: 503, body: "service unavailable")
    assert_raises(WhisperClient::TransportError) { WhisperClient.new(@path).transcribe }
  end

  test "a reset, an early EOF or a TLS failure is retryable too, e.g. while the sidecar restarts" do
    [ Errno::ECONNRESET, EOFError, OpenSSL::SSL::SSLError, Errno::EHOSTUNREACH ].each do |error|
      stub_request(:post, @url).to_raise(error)
      assert_raises(WhisperClient::TransportError, error.name) { WhisperClient.new(@path).transcribe }
    end
  end

  test "raises TransportError on a connection timeout" do
    stub_request(:post, @url).to_timeout
    assert_raises(WhisperClient::TransportError) { WhisperClient.new(@path).transcribe }
  end

  test "raises TransportError on an unparseable success body" do
    stub_request(:post, @url).to_return(status: 200, body: "<<not json>>")
    assert_raises(WhisperClient::TransportError) { WhisperClient.new(@path).transcribe }
  end

  # === transcribe_call ===

  test "an Italian number: Whisper is told Italian and no language is reported" do
    asked = stub_answers({ text: " Pronto, sono Mario " })

    heard = transcribe_call("+393331112222")

    assert_equal [ "Pronto, sono Mario", nil ], [ heard.text, heard.language ]
    assert_equal [ "it" ], asked
  end

  test "a withheld number is no foreign number" do
    asked = stub_answers({ text: "Pronto" })

    assert_nil transcribe_call("anonymous").language
    assert_equal [ "it" ], asked
  end

  test "a foreign number: Whisper is not told the language and reports it" do
    asked = stub_answers(verbose("Bonjour, je suis Marie", "fr"))

    heard = transcribe_call("+33612345678")

    assert_equal [ "Bonjour, je suis Marie", "fr" ], [ heard.text, heard.language ]
    assert_equal [ nil ], asked
  end

  test "a language that is not credible, or missing, is replaced by the language of the greeting" do
    {
      "not spoken by callers in Italy" => verbose("Diolch yn fawr", "cy"),
      "very unlikely words"            => verbose("Merci merci", "fr", avg_logprob: -1.6),
      "no language in the answer"      => { text: "Hello, this is Tom" },
      "no words"                       => { text: "", language: "fr", segments: [] }
    }.each do |reason, answer|
      asked = stub_answers(answer, { text: "Hello, this is Tom" })

      heard = transcribe_call("+447700900000")

      assert_equal [ "Hello, this is Tom", nil ], [ heard.text, heard.language ], reason
      assert_equal [ nil, "en" ], asked, reason
    end
  end

  test "the language is believed when the answer does not say how likely the words are" do
    stub_answers({ text: "Bonjour", language: "fr" })
    assert_equal "fr", transcribe_call("+33612345678").language
  end

  test "a silent recording, on which the sidecar fails without a language, is still silence" do
    asked = stub_answers(500, { text: "" })

    assert_equal({ text: "", language: nil }, transcribe_call("+33612345678").to_h)
    assert_equal [ nil, "en" ], asked
  end

  test "a sidecar that is gone is not asked twice about a foreign number" do
    down = stub_request(:post, @url).to_timeout
    assert_raises(WhisperClient::TransportError) { transcribe_call("+33612345678") }
    assert_requested down, times: 1
  end

  test "two requests about a foreign number share the time of one" do
    client, asked = client_on_a_clock(100)
    assert_equal "Hello", client.transcribe_any_language.text
    assert_equal [ 120, 20 ], asked

    client, asked = client_on_a_clock(121)
    assert_raises(WhisperClient::TransportError) { client.transcribe_any_language }
    assert_equal [ 120 ], asked
  end

  test "every plausible language has a name for the owner" do
    %i[it en].each do |locale|
      assert_equal WhisperClient::PLAUSIBLE_LANGUAGES.sort, I18n.t(:languages, locale: locale).keys.map(&:to_s).sort
    end
  end

  test "asks Whisper to skip silence, on which it can loop" do
    captured = nil
    stub_request(:post, @url)
      .with { |req| captured = req.body.to_s; true }
      .to_return(status: 200, body: { text: "x" }.to_json)
    WhisperClient.new(@path).transcribe
    assert_match(/name="vad_filter"\r?\n\r?\ntrue\b/m, captured)
  end

  test "clamps an unsupported language to it" do
    captured = nil
    stub_request(:post, @url)
      .with { |req| captured = req.body.to_s; true }
      .to_return(status: 200, body: { text: "x" }.to_json)
    WhisperClient.new(@path, language: "fr").transcribe
    assert_match(/name="language"\r?\n\r?\nit\b/m, captured)
  end

  private

  def transcribe_call(from_number)
    WhisperClient.transcribe_call(Call.new(tenant: tenants(:default), from_number: from_number), @path)
  end

  # A client whose requests take that many seconds each and name no language.
  # Also returns the time each request was given.
  def client_on_a_clock(seconds)
    clock = 0
    asked = []
    client = WhisperClient.new(@path, language: "en")
    client.define_singleton_method(:monotonic_now) { clock }
    client.define_singleton_method(:post) do |timeout:, **|
      asked << timeout
      clock += seconds
      { "text" => "Hello" }
    end
    [ client, asked ]
  end

  def verbose(text, language, avg_logprob: -0.3)
    { task: "transcribe", language: language, duration: 2.0, text: text, words: nil,
      segments: [ { id: 1, text: text, avg_logprob: avg_logprob } ] }
  end

  # Gives these answers in turn (a number is an HTTP error). Returns the list of
  # languages Whisper was told, nil for "listen yourself".
  def stub_answers(*answers)
    [].tap do |asked|
      stub_request(:post, @url).to_return do |request|
        asked << request.body.to_s[/name="language"\r?\n\r?\n(\w+)/, 1]
        answer = answers.shift
        answer.is_a?(Integer) ? { status: answer } : { status: 200, body: answer.to_json }
      end
    end
  end
end
