class WhisperClient
  ALLOWED_LANGUAGES = %w[it en].freeze

  # What somebody calling a number in Italy may speak. On noise or a word or two
  # Whisper guesses anything, Welsh and Hawaiian included. The names shown to the
  # owner are in config/locales/languages.*.yml.
  PLAUSIBLE_LANGUAGES = %w[ar de en es fr it nl pl pt ro ru sq uk zh].freeze

  # Below this average, Whisper itself counts a transcription as failed. The
  # sidecar does not say how sure it was of the language; words of the wrong
  # language come out this unlikely.
  MIN_AVG_LOGPROB = -1.0

  # `language` is what Whisper heard; nil when it was told, or when what it heard
  # is not credible.
  Result = Data.define(:text, :language)

  # Seconds one recording may take, however many requests it needs: the only
  # screening thread waits for them.
  TIME_BUDGET = 120
  # A sidecar that is down should fail in seconds.
  OPEN_TIMEOUT = 5

  # Raised when transcription could not be obtained because of a transport
  # failure (sidecar down, 5xx, timeout, unparseable body) — as opposed to a
  # successful call that legitimately returned an empty transcript. Callers
  # (ScreeningJob) retry on this so a Whisper outage doesn't get committed as
  # "the caller said nothing" (status: :unknown).
  class TransportError < StandardError; end

  # The sidecar is there, but answered with an error.
  class ErrorAnswer < TransportError; end

  # What the caller says in a recording of this call. Whisper is told the
  # language, because it mishears it in short clips; only for a foreign number,
  # which says little about the language, it has to listen for it.
  def self.transcribe_call(call, audio_file_path)
    client = new(audio_file_path, language: LanguageResolver.for(call))
    return client.transcribe_any_language if LanguageResolver.foreign_number?(call)
    Result.new(text: client.transcribe.strip, language: nil)
  end

  # False when nothing answers there. A slow or failing sidecar can still be
  # "available".
  def self.available?
    HTTParty.get("#{base_url}/health", open_timeout: 5, read_timeout: 5).code < 500
  rescue *NetworkErrors::TRANSIENT, HTTParty::Error
    false
  end

  def self.base_url
    ENV.fetch("WHISPER_API_URL", "http://faster-whisper:8000")
  end

  def initialize(audio_file_path, language: "it")
    @audio_file_path = audio_file_path
    @language = ALLOWED_LANGUAGES.include?(language.to_s) ? language.to_s : "it"
  end

  # Returns the transcript String (possibly "" when the caller genuinely said
  # nothing). Raises TransportError on any transport/parse failure.
  def transcribe(timeout: TIME_BUDGET)
    post(timeout: timeout, language: @language, response_format: "json")["text"].to_s
  end

  # Returns a Result. Falls back to `transcribe` when Whisper heard no words, or
  # reports no language or one that is not credible, in the time that is left.
  def transcribe_any_language
    deadline = monotonic_now + TIME_BUDGET
    heard = listen
    return heard if heard

    remaining = deadline - monotonic_now
    raise TransportError, "no time left for a second request" unless remaining.positive?
    Result.new(text: transcribe(timeout: remaining).strip, language: nil)
  end

  private

  def listen
    # Only this format names the language.
    answer = post(timeout: TIME_BUDGET, response_format: "verbose_json")
    text = answer["text"].to_s.strip
    Result.new(text: text, language: answer["language"]) if text.present? && credible_language?(answer)
  rescue ErrorAnswer
    # Without a language to go by, the sidecar fails on a recording in which it
    # finds no speech at all.
    nil
  end

  def credible_language?(answer)
    return false unless PLAUSIBLE_LANGUAGES.include?(answer["language"])
    logprobs = Array(answer["segments"]).filter_map { |segment| segment["avg_logprob"] }
    logprobs.empty? || logprobs.sum / logprobs.size >= MIN_AVG_LOGPROB
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def post(timeout:, **options)
    response = File.open(@audio_file_path, "rb") do |audio|
      HTTParty.post(
        "#{self.class.base_url}/v1/audio/transcriptions",
        multipart: true,
        body: {
          file: audio,
          model: "Systran/faster-whisper-medium",
          # Skips silence and noise. Without it Whisper can loop on them: a
          # five-second recording came back as hundreds of "No, no, no".
          vad_filter: "true",
          **options
        },
        headers: { "X-Request-ID" => Current.request_id.to_s },
        open_timeout: [ OPEN_TIMEOUT, timeout ].min,
        read_timeout: timeout
      )
    end

    unless response.success?
      # Log only the status + a truncated body — the body can echo back
      # transcription content (caller PII) into STDOUT logs.
      Rails.logger.error("Whisper transcription failed: HTTP #{response.code} #{response.body.to_s.first(200)}")
      raise ErrorAnswer, "Whisper HTTP #{response.code}"
    end

    JSON.parse(response.body)
  rescue *NetworkErrors::TRANSIENT, JSON::ParserError, HTTParty::Error => e
    Rails.logger.error("WhisperClient transport error: #{e.class}: #{e.message}")
    raise TransportError, "#{e.class}: #{e.message}"
  end
end
