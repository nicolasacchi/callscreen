# Runs after a voicemail message is saved by Telnyx: downloads it, transcribes
# it and lets NotifyJob tell the owner.
class TranscribeRecordingJob < ApplicationJob
  include RetryableTransport  # provides RETRYABLE (shared transient transport errors)

  queue_as :default
  discard_on ActiveRecord::RecordNotFound

  retry_on(*RETRYABLE, wait: :polynomially_longer, attempts: 4) do |job, error|
    report_failure(job.arguments.first, error)
  end

  def self.report_failure(call_id, error)
    Rails.logger.error("TranscribeRecordingJob failed for call #{call_id} (#{error.class.name})")
    Sentry.capture_exception(error) if defined?(Sentry)
    call = Call.find_by(id: call_id)
    return if call.nil? || call.spam?

    # With the audio downloaded only the transcription failed (e.g. a Whisper
    # outage): a voicemail the operator can still listen to via the authenticated
    # recording playback. Without it there is nothing to listen to.
    fallback = call.recording_local_path.present? ? :voicemail : :failed
    call.update!(status: fallback) unless %w[voicemail completed].include?(call.status)
    NotifyJob.perform_later(call.id)
  end

  def perform(call_id)
    call = Call.find(call_id)

    local_path = RecordingDownloader.fetch(call)
    call.update!(recording_local_path: local_path)

    transcript = WhisperClient.new(local_path, language: LanguageResolver.for(call)).transcribe.strip

    # Blocked or marked as spam while this ran: that verdict stands, and there is
    # nothing to announce.
    return call.update!(voicemail_transcript: transcript) if call.reload.spam?

    # A recording without words is somebody who hung up after the beep.
    call.update!(voicemail_transcript: transcript, status: transcript.blank? ? :unknown : :completed)
    NotifyJob.perform_later(call.id)
  rescue *RETRYABLE
    raise # defer to retry_on; report_failure runs once on exhaustion
  rescue => e
    self.class.report_failure(call_id, e)
    raise
  end
end
