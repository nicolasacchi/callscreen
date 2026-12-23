require "test_helper"
require_relative "../support/ntfy_push_helper"

class TranscribeRecordingJobTest < ActiveJob::TestCase
  include NtfyPushHelper

  setup do
    @call = calls(:screening)
    @call.tenant.update!(admin_locale: "it")
    @call.update!(recording_url: "https://api.telnyx.com/v2/recordings/abc/download.wav")
    @whisper_url = "#{ENV['WHISPER_API_URL']}/v1/audio/transcriptions"
    @ntfy_url = ENV["NTFY_URL"]
  end

  test "successful path: downloads, transcribes, notifies, marks completed" do
    stub_request(:get, @call.recording_url).to_return(status: 200, body: "FAKE_WAV_BYTES")
    stub_request(:post, @whisper_url).to_return(
      status: 200, body: { text: "Buongiorno, sono Mario" }.to_json
    )
    stub_request(:post, @ntfy_url).to_return(status: 200, body: "")

    perform_enqueued_jobs do
      TranscribeRecordingJob.perform_later(@call.id)
    end

    @call.reload
    assert_equal "completed", @call.status
    assert_equal "Buongiorno, sono Mario", @call.voicemail_transcript
    assert_not_nil @call.notified_at
    expected_path = StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s
    assert_equal expected_path, @call.recording_local_path
    assert File.exist?(expected_path)
  ensure
    FileUtils.rm_f(expected_path) if defined?(expected_path) && expected_path
  end

  test "a message in another language is announced with the language" do
    @call.update!(from_number: "+33612345678", routing: { "disposition" => "voicemail", "basis" => "contact" })
    push = transcribe("Bonjour, c'est Marie", language: "fr")

    assert_equal "fr", @call.reload.detected_language
    assert_includes push_lines(push), "In francese: «Bonjour, c'est Marie»"
  end

  test "rejects untrusted recording URL host (SSRF guard)" do
    @call.update!(recording_url: "https://attacker.example.com/leak")
    stub_request(:post, @ntfy_url).to_return(status: 200, body: "")

    assert_raises(StandardError) do
      TranscribeRecordingJob.new.perform(@call.id)
    end

    @call.reload
    assert_equal "failed", @call.status
    # critically: no HTTP request is made to the attacker host
    assert_not_requested :get, "https://attacker.example.com/leak"
  end

  test "accepts Telnyx's S3 recording URLs" do
    s3_url = "https://s3.amazonaws.com/telephony-recorder-prod/abc/recording.mp3?X-Amz-Signature=xyz"
    @call.update!(recording_url: s3_url)
    stub_request(:get, s3_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 200, body: { text: "ciao" }.to_json)
    stub_request(:post, @ntfy_url).to_return(status: 200, body: "")

    perform_enqueued_jobs do
      TranscribeRecordingJob.perform_later(@call.id)
    end

    @call.reload
    assert_equal "completed", @call.status
    assert_equal "ciao", @call.voicemail_transcript
  ensure
    expected = StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s
    FileUtils.rm_f(expected)
  end

  test "does NOT send TELNYX_API_KEY to S3 hosts (auth leakage guard)" do
    s3_url = "https://telephony-recorder-prod.s3.amazonaws.com/abc/recording.mp3?X-Amz-Signature=xyz"
    @call.update!(recording_url: s3_url)
    stub_request(:get, s3_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 200, body: { text: "x" }.to_json)
    stub_request(:post, @ntfy_url).to_return(status: 200, body: "")

    perform_enqueued_jobs do
      TranscribeRecordingJob.perform_later(@call.id)
    end

    # Authorization header must NOT contain the Telnyx key when fetching S3
    assert_requested :get, s3_url do |req|
      !req.headers.key?("Authorization") ||
        !req.headers["Authorization"].include?(ENV["TELNYX_API_KEY"])
    end
  ensure
    expected = StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s
    FileUtils.rm_f(expected)
  end

  test "DOES send TELNYX_API_KEY to telnyx.com hosts" do
    telnyx_url = "https://api.telnyx.com/v2/recordings/abc/download.wav"
    @call.update!(recording_url: telnyx_url)
    stub_request(:get, telnyx_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 200, body: { text: "x" }.to_json)
    stub_request(:post, @ntfy_url).to_return(status: 200, body: "")

    perform_enqueued_jobs do
      TranscribeRecordingJob.perform_later(@call.id)
    end

    assert_requested :get, telnyx_url,
                     headers: { "Authorization" => "Bearer #{ENV['TELNYX_API_KEY']}" }
  ensure
    expected = StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s
    FileUtils.rm_f(expected)
  end

  test "Whisper transport failure raises (retryable, deferred to retry — not silently completed)" do
    stub_request(:get, @call.recording_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 500, body: "internal error")

    # A Whisper outage now raises TransportError so the job retries, instead
    # of silently marking the voicemail "completed" with placeholder text.
    assert_raises(WhisperClient::TransportError) do
      TranscribeRecordingJob.new.perform(@call.id)
    end
    assert_not_equal "completed", @call.reload.status
  ensure
    expected = StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s
    FileUtils.rm_f(expected)
  end

  test "download HTTP error raises and sets status :failed" do
    stub_request(:get, @call.recording_url).to_return(status: 404, body: "not found")
    stub_request(:post, @ntfy_url).to_return(status: 200, body: "")

    assert_raises(StandardError) { TranscribeRecordingJob.new.perform(@call.id) }
    assert_equal "failed", @call.reload.status
  end

  test "voicemail push routes to the tenant's ntfy_url and carries action buttons" do
    @call.tenant.update!(ntfy_url: "https://ntfy.example.test/tenant-topic")
    stub_request(:get, @call.recording_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 200, body: { text: "ciao" }.to_json)
    stub_request(:post, "https://ntfy.example.test/tenant-topic").to_return(status: 200)

    perform_enqueued_jobs { TranscribeRecordingJob.perform_later(@call.id) }

    assert_requested :post, "https://ntfy.example.test/tenant-topic" do |req|
      req.headers["Actions"].to_s.include?("/policy/allow") &&
        req.headers["Click"].to_s.end_with?("/admin/calls/#{@call.id}")
    end
    assert_not_requested :post, @ntfy_url # NOT the ENV default
  ensure
    FileUtils.rm_f(StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s)
  end

  test "a saved contact's message is announced by name, without any verdict" do
    @call.contact.update!(name: "Mario Rossi")
    @call.update!(duration_seconds: 12, routing: { "disposition" => "ring", "basis" => "contact", "ring" => "no_answer" },
                  external_lookup_meta: { "contact_id" => 7, "via" => "own", "name" => "Mario Rossi" },
                  ai_classification: { "classification" => "legit", "confidence" => 0.9 })
    push = transcribe("Ci vediamo domani")

    assert_equal "📨 Mario Rossi ha lasciato un messaggio (12 s)", push_title(push)
    assert_equal [ "Da: +393331111111", "Il telefono ha squillato, ma non ha risposto nessuno.",
                   "«Ci vediamo domani»" ], push_lines(push)
    assert_equal [ "Richiama", "WhatsApp", "Filtra" ], button_labels(push)
  end

  test "a stranger's message after the open mode says why they got through" do
    @call.update!(routing: { "disposition" => "ring", "basis" => "mode", "mode" => "open", "ring" => "no_answer" })
    push = transcribe("Sono il corriere")

    assert_equal "📨 +393331111111 ha lasciato un messaggio", push_title(push)
    assert_equal [ "Da: +393331111111", "Cellulare",
                   "Non è tra i tuoi contatti: è passato perché aspettavi una chiamata.",
                   "Il telefono ha squillato, ma non ha risposto nessuno.",
                   "«Sono il corriere»" ], push_lines(push)
  end

  test "a recording without words is a missed call, not a message" do
    @call.contact.update!(name: "Mario Rossi")
    @call.update!(duration_seconds: 1, routing: { "disposition" => "ring", "basis" => "contact", "ring" => "no_answer" },
                  external_lookup_meta: { "contact_id" => 7, "via" => "own", "name" => "Mario Rossi" })
    push = transcribe(" ")

    assert_equal "unknown", @call.reload.status
    assert_equal "📞 Chiamata persa: Mario Rossi", push_title(push)
    assert_equal [ "Da: +393331111111", "Il telefono ha squillato, ma non ha risposto nessuno.",
                   "Non ha lasciato un messaggio." ], push_lines(push)
  end

  test "a stranger who stays silent after the beep is a missed call too" do
    @call.update!(routing: { "disposition" => "voicemail", "basis" => "mode", "mode" => "open", "ring_skip" => "already_rang" })
    push = transcribe("")

    assert_equal "📞 Chiamata persa: +393331111111", push_title(push)
    assert_equal "Non ha lasciato un messaggio.", push_lines(push).last
  end

  test "a push ntfy refused is sent again, with the words" do
    @call.update!(routing: { "disposition" => "voicemail", "basis" => "contact" })
    stub_request(:get, @call.recording_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 200, body: { text: "Richiamami" }.to_json)
    answers = [ 503, 200 ]
    bodies = []
    stub_request(:post, @ntfy_url).to_return do |request|
      bodies << request.body.dup.force_encoding("UTF-8")
      { status: answers.shift }
    end

    perform_enqueued_jobs { TranscribeRecordingJob.perform_later(@call.id) }

    assert_equal 2, bodies.size
    assert_includes bodies.last, "«Richiamami»"
    assert_not_nil @call.reload.notified_at
  ensure
    FileUtils.rm_f(StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s)
  end

  test "a call blocked in the meantime stays spam and is not announced" do
    @call.update!(status: :spam)
    stub_request(:get, @call.recording_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 200, body: { text: "Compra subito" }.to_json)

    assert_no_enqueued_jobs(only: NotifyJob) { TranscribeRecordingJob.new.perform(@call.id) }

    assert_equal "spam", @call.reload.status
    assert_equal "Compra subito", @call.voicemail_transcript
  ensure
    FileUtils.rm_f(StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s)
  end

  test "report_failure says whose message was lost when there is no audio" do
    pushes = capture_pushes

    perform_enqueued_jobs do
      TranscribeRecordingJob.report_failure(@call.id, RecordingDownloader::TransientError.new("gone"))
    end

    push = pushes.sole
    assert_equal "failed", @call.reload.status
    assert_equal "⚠️ Messaggio perso: +393331111111", push_title(push)
    assert push.headers["Click"].end_with?("/admin/calls/#{@call.id}")
  end

  test "a completed voicemail whose audio never arrived is reported as lost, not as a message" do
    @call.update!(status: :completed)
    pushes = capture_pushes

    perform_enqueued_jobs do
      TranscribeRecordingJob.report_failure(@call.id, RecordingDownloader::TransientError.new("gone"))
    end

    assert_equal "⚠️ Messaggio perso: +393331111111", push_title(pushes.sole)
  end

  test "report_failure degrades to :voicemail with a listen-in-app push when audio was downloaded" do
    @call.update!(recording_local_path: StoragePaths::RECORDINGS.join("x.wav").to_s, notified_at: nil)
    stub_request(:post, @ntfy_url).to_return(status: 200)

    perform_enqueued_jobs do
      TranscribeRecordingJob.report_failure(@call.id, WhisperClient::TransportError.new("whisper down"))
    end

    assert_equal "voicemail", @call.reload.status
    assert_requested :post, @ntfy_url do |req|
      req.headers["Title"].to_s.include?("ha lasciato un messaggio") &&
        req.body.to_s.include?("ascolta la registrazione")
    end
  end

  test "report_failure does not double-alert a call that was already notified" do
    @call.update!(notified_at: 5.minutes.ago)
    stub_request(:post, @ntfy_url).to_return(status: 200)

    perform_enqueued_jobs do
      TranscribeRecordingJob.report_failure(@call.id, WhisperClient::TransportError.new("whisper down"))
    end

    assert_not_requested :post, @ntfy_url
  end

  private

  # Runs the job on a recording that says `text` and returns its push.
  def transcribe(text, language: nil)
    stub_request(:get, @call.recording_url).to_return(status: 200, body: "FAKE_WAV")
    stub_request(:post, @whisper_url).to_return(status: 200, body: { text: text, language: language }.compact.to_json)
    pushes = capture_pushes
    perform_enqueued_jobs { TranscribeRecordingJob.perform_later(@call.id) }
    pushes.sole
  ensure
    FileUtils.rm_f(StoragePaths::RECORDINGS.join("#{@call.call_sid}.wav").to_s)
  end
end
