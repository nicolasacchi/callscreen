require "test_helper"
require_relative "../support/ntfy_push_helper"

class LateTranscriptionJobTest < ActiveJob::TestCase
  include NtfyPushHelper

  LATE_LINE = "Ora c'è la trascrizione: non è una nuova chiamata.".freeze

  setup do
    @tenant = tenants(:default)
    @tenant.update!(admin_locale: "it")
    @files = []
    stub_health
  end

  teardown { FileUtils.rm_f(@files) }

  test "Whisper down, then up: the words arrive with a summary and one more push" do
    call = left_message("late-1", from: "+33612345678", status: :screening, notified_at: nil)
    pushes = capture_pushes
    perform_enqueued_jobs(only: NotifyJob) do
      ScreeningJob.report_terminal_failure(call.id, WhisperClient::TransportError.new("down"))
    end
    assert_includes push_lines(pushes.sole), "Trascrizione non disponibile: ascolta la registrazione nell'app."

    stub_request(:get, health_url).to_timeout
    whisper = stub_whisper("Bonjour, je suis Marie", language: "fr")
    8.times { run_job }
    assert_not_requested whisper
    assert_equal 1, pushes.size

    stub_health
    stub_classifier("legit", summary: "Marie vuole essere richiamata.")
    3.times { run_job }

    call.reload
    assert_equal [ "Bonjour, je suis Marie" ] * 2, [ call.screening_transcript, call.voicemail_transcript ]
    assert_equal [ "fr", "completed", "Marie vuole essere richiamata." ],
                 [ call.detected_language, call.status, call.ai_summary ]
    assert_requested whisper, times: 1
    assert_equal 2, pushes.size
    assert_equal LATE_LINE, push_lines(pushes.last).first
    assert_includes push_lines(pushes.last), "In francese: «Bonjour, je suis Marie»"
    assert_includes push_lines(pushes.last), "Marie vuole essere richiamata."
    assert_not_nil call.notified_at
  end

  test "a message of somebody who was let through is never sent to the classifier" do
    call = left_message("late-2", disposition: "ring")
    stub_whisper("Ci vediamo domani")
    classifier = stub_classifier("legit", summary: "x")
    pushes = capture_pushes

    run_job

    assert_not_requested classifier
    assert_equal [ "Ci vediamo domani", nil, nil ],
                 [ call.reload.voicemail_transcript, call.screening_transcript, call.ai_classification ]
    assert_equal LATE_LINE, push_lines(pushes.sole).first
  end

  test "a message reported as lost is announced with its words once its audio is there" do
    call = left_message("late-3", status: :failed, disposition: "voicemail")
    stub_whisper("Richiamami")
    pushes = capture_pushes

    run_job

    assert_equal "completed", call.reload.status
    assert_includes push_title(pushes.sole), "ha lasciato un messaggio"
    assert_includes push_lines(pushes.sole), "«Richiamami»"
  end

  test "more than six hours later, or once the owner is done with the call, the text is stored without a push" do
    old = left_message("late-4", created_at: 7.hours.ago, disposition: "voicemail")
    handled = left_message("late-5", handled_at: 5.minutes.ago, disposition: "voicemail")
    stub_whisper("Richiamami")
    pushes = capture_pushes

    2.times { run_job }

    assert_equal [ "Richiamami" ] * 2, [ old, handled ].map { |call| call.reload.voicemail_transcript }
    assert_empty pushes
    assert_not_nil old.reload.notified_at, "without a new push, the first one still counts"
  end

  test "a verdict of spam reached late does not take the message away from the owner" do
    call = left_message("late-6")
    stub_whisper("Offerta luce e gas")
    stub_classifier("spam", summary: "Offerta luce e gas.")
    capture_pushes

    run_job

    assert_equal %w[completed spam], [ call.reload.status, call.ai_classification["classification"] ]
  end

  test "a classifier that does not answer costs the summary, not the text" do
    call = left_message("late-7")
    stub_whisper("Sono Mario")
    stub_request(:post, SpamClassifier::ENDPOINT).to_return(status: 401)
    capture_pushes

    run_job

    assert_equal [ "Sono Mario", nil ], [ call.reload.voicemail_transcript, call.ai_classification ]
  end

  test "a recording in which nobody speaks becomes a call without a message, silently" do
    call = left_message("late-8")
    stub_whisper("")
    pushes = capture_pushes

    2.times { run_job }

    assert_equal [ "unknown", "" ], [ call.reload.status, call.voicemail_transcript ]
    assert_empty pushes
  end

  test "a recording that keeps failing is tried three times, and does not hold up the others" do
    broken = left_message("late-9", created_at: 1.hour.ago, disposition: "voicemail")
    fine = left_message("late-10", created_at: 2.hours.ago, disposition: "voicemail")
    pushes = capture_pushes
    answers = [ { status: 500 }, { status: 200, body: { text: "Richiamami" }.to_json } ]
    whisper = stub_request(:post, whisper_url).to_return { answers.shift || { status: 500 } }

    run_job
    assert_nil fine.reload.voicemail_transcript, "a failure ends the run"
    6.times { run_job }

    assert_equal "Richiamami", fine.reload.voicemail_transcript
    assert_requested whisper, times: 4
    assert_equal [ nil, "voicemail", 3 ],
                 [ broken.reload.voicemail_transcript, broken.status, broken.late_transcription_tries ]
    assert_equal 1, pushes.size
  end

  test "at most five recordings per run" do
    7.times { |i| left_message("late-many-#{i}", from: "+3933311100#{i}0", disposition: "voicemail") }
    whisper = stub_whisper("Pronto")
    capture_pushes

    run_job
    assert_requested whisper, times: 5
    run_job
    assert_requested whisper, times: 7
  end

  test "leaves alone what is not waiting for a transcription" do
    left_message("late-11", status: :completed, notified_at: nil, created_at: 10.minutes.ago) # its own job is still trying
    left_message("late-12", status: :spam)
    left_message("late-13", created_at: 4.days.ago)
    left_message("late-14", voicemail_transcript: "", status: :completed)
    FileUtils.rm_f(left_message("late-15").recording_local_path)
    whisper = stub_whisper("Pronto")

    run_job

    assert_not_requested whisper
  end

  test "does not bring back a transcript that was deleted after the retention time" do
    Setting.set("auto_delete_transcripts_days", "1")
    left_message("late-16", created_at: 30.hours.ago, status: :completed)
    whisper = stub_whisper("Pronto")

    run_job

    assert_not_requested whisper
  end

  test "a call the owner marks as spam while Whisper listens stays spam, without a push" do
    call = left_message("late-17", disposition: "voicemail")
    pushes = capture_pushes
    stub_request(:post, whisper_url).to_return do
      Call.find(call.id).update!(status: :spam)
      { status: 200, body: { text: "Compra subito" }.to_json }
    end

    run_job

    assert_equal [ "spam", "Compra subito" ], [ call.reload.status, call.voicemail_transcript ]
    assert_empty pushes
  end

  private

  def run_job
    perform_enqueued_jobs(only: NotifyJob) { LateTranscriptionJob.new.perform }
  end

  # A recording whose transcription failed, announced without its text.
  def left_message(sid, from: "+393331112222", status: :voicemail, disposition: "screen", **attributes)
    path = StoragePaths::RECORDINGS.join("#{sid}.wav").to_s
    File.binwrite(path, "RIFF dummy wav")
    @files << path
    @tenant.calls.create!(
      call_sid: sid, call_control_id: sid, from_number: from, status: status, flow_state: "done",
      recording_url: "https://api.telnyx.com/v2/recordings/#{sid}.wav", recording_local_path: path,
      routing: { "disposition" => disposition, "basis" => "default" },
      created_at: 30.minutes.ago, notified_at: 20.minutes.ago, **attributes
    )
  end

  def whisper_url = "#{ENV["WHISPER_API_URL"]}/v1/audio/transcriptions"
  def health_url = "#{ENV["WHISPER_API_URL"]}/health"

  def stub_health
    stub_request(:get, health_url).to_return(status: 200, body: "OK")
  end

  def stub_whisper(text, language: nil)
    stub_request(:post, whisper_url).to_return(status: 200, body: { text: text, language: language }.compact.to_json)
  end

  def stub_classifier(classification, summary:)
    verdict = { classification: classification, confidence: 0.95, reason: "ok", summary: summary }
    stub_request(:post, SpamClassifier::ENDPOINT)
      .to_return(status: 200, body: { choices: [ { message: { content: verdict.to_json } } ] }.to_json)
  end
end
