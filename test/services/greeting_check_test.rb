require "test_helper"

class GreetingCheckTest < ActiveSupport::TestCase
  URL = "#{ENV['WHISPER_API_URL']}/v1/audio/transcriptions".freeze
  GREETING = "Ciao, sono impegnato. Dimmi di cosa hai bisogno e ti richiamerò più tardi.".freeze
  BILINGUAL = "Sono impegnato, lasciate un messaggio. Hi, I'm busy, please leave a message. This call is recorded.".freeze

  setup do
    @path = Rails.root.join("tmp", "greeting_check_test.wav")
    write_wav(seconds: 3)
  end

  teardown { FileUtils.rm_f(@path) }

  test "case, punctuation, accents and small mishearings are not problems" do
    [
      GREETING,
      "ciao sono impegnato dimmi di cosa hai bisogno e ti richiamero piu tardi",
      "Ciao, sono impegnato. Dimmi di cosa hai bisogno, ti richiamerà più tardi.",
      "Ciao, sono impegnato. Dimmi di che cosa hai bisogno e ti richiamerò più tardi. E"
    ].each do |heard|
      hears(heard)
      result = check(GREETING)
      assert result.ok?, "#{heard} → #{result.reason}"
      assert_equal heard, result.heard
      assert_nil result.reason
    end
  end

  test "invented words at the end" do
    hears("#{GREETING} Grazie a tutti.")
    assert_failed :extra_end, check(GREETING)
  end

  test "a single invented word is enough, also after a long last word" do
    hears("Grazie per aver chiamato. Arrivederci. Ciao.")
    assert_failed :extra_end, check("Grazie per aver chiamato. Arrivederci.")
  end

  test "invented words at the start" do
    hears("Allora bene. #{GREETING}")
    assert_failed :extra_start, check(GREETING)
  end

  test "a first word said twice is an extra word at the start" do
    hears("Ciao, #{GREETING}")
    assert_failed :extra_start, check(GREETING)
  end

  test "parts that were skipped" do
    [
      "Ciao, sono impegnato.",
      "Dimmi di cosa hai bisogno e ti richiamerò più tardi.",
      "Ciao, sono impegnato e ti richiamerò più tardi.",
      ""
    ].each do |heard|
      hears(heard)
      assert_failed :missing, check(GREETING), heard
    end
  end

  test "a skipped last word, but not one lost in the middle" do
    hears("Grazie per aver chiamato.")
    assert_failed :missing, check("Grazie per aver chiamato. Arrivederci.")

    hears("Ciao, sono impegnato. Dimmi di cosa hai e ti richiamerò più tardi.")
    assert check(GREETING).ok?
  end

  test "a one-word greeting that says something else" do
    hears("Benissimo.")
    refute check("Arrivederci.").ok?
  end

  test "numbers in digits or in words" do
    text = "Richiama dopo le 15:30 oppure prema uno. Interno 35."
    [
      "Richiama dopo le quindici e trenta, oppure prema 1. Interno trentacinque.",
      "Richiama dopo le 15.30 oppure prema uno. Interno 35."
    ].each do |heard|
      hears(heard)
      assert check(text).ok?, heard
    end

    hears("Call me after three thirty")
    assert check("Call me after 3:30", language: "en").ok?
    hears("Sconto del dieci per cento")
    assert check("Sconto del 10%").ok?
  end

  test "words written together or apart" do
    hears("Please leave a voice mail. Good bye.")
    assert check("Please leave a voicemail. Goodbye.", language: "en").ok?
  end

  test "a bilingual text passes although each reading understands only half of it" do
    hears_in("it" => "Sono impegnato, lasciate un messaggio. Ciao, sono occupato, per favore lasciate un messaggio adesso. Questa chiamata è registrata qui.",
             "en" => "I am busy, leave a message. Hi, I'm busy, please leave a message. This call is recorded.")
    assert check(BILINGUAL).ok?
  end

  test "a bilingual text with invented words at the end fails" do
    hears("#{BILINGUAL} Thank you very much.")
    assert_failed :extra_end, check(BILINGUAL)
  end

  test "a text in one language is transcribed once" do
    hears("#{GREETING} Grazie a tutti.")
    check(GREETING)
    assert_requested :post, URL, times: 1
  end

  test "audio much longer than the text" do
    hears("Arrivederci.")
    write_wav(seconds: 2)
    assert check("Arrivederci.").ok?

    write_wav(seconds: 9)
    assert_failed :too_long, check("Arrivederci.")
  end

  test "Whisper down: unchecked, which is not a failure" do
    stub_request(:post, URL).to_timeout
    result = check(GREETING)
    assert result.ok?
    assert result.unchecked?
    assert_equal :whisper_unavailable, result.reason
  end

  test "more invented words count as more mistakes" do
    hears("#{GREETING} Grazie.")
    few = check(GREETING).mistakes
    hears("#{GREETING} Grazie mille a tutti quanti.")
    assert_operator check(GREETING).mistakes, :>, few
  end

  test "every catalog text passes when it is heard as written" do
    texts = GreetingCatalog::VARIANTS.map(&:text_by_language) + GreetingCatalog::SYSTEM_PHRASES.values +
            GreetingCatalog::SPAM_RESPONSE_PHRASES.map { |phrase| { "it" => phrase[:text_it], "en" => phrase[:text_en] } }
    texts.each do |by_language|
      by_language.each do |language, text|
        hears(text)
        assert check(text, language: language).ok?, text
      end
    end
  end

  private

  def check(text, language: "it")
    GreetingCheck.call(@path, text, language: language)
  end

  def assert_failed(reason, result, message = nil)
    refute result.ok?, message
    assert_equal reason, result.reason, message
  end

  def hears(text)
    stub_request(:post, URL).to_return(status: 200, body: { text: text }.to_json)
  end

  def hears_in(texts)
    texts.each do |language, text|
      stub_request(:post, URL)
        .with { |request| request.body.to_s.b.match?(/name="language"\r?\n\r?\n#{language}\b/m) }
        .to_return(status: 200, body: { text: text }.to_json)
    end
  end

  # Silence at 1000 bytes a second.
  def write_wav(seconds:)
    data = "\x80".b * (seconds * 1000)
    format = [ 1, 1, 1000, 1000, 1, 8 ].pack("vvVVvv")
    File.binwrite(@path, "RIFF".b + [ 36 + data.bytesize ].pack("V") + "WAVE" \
                         "fmt ".b + [ 16 ].pack("V") + format + "data" + [ data.bytesize ].pack("V") + data)
  end
end
