# Deletes what Telnyx keeps of a call its owner deleted (CallEraser).
class DeleteTelnyxRecordingsJob < ApplicationJob
  # Nobody waits for it, and :default is for calls.
  queue_as :rendering

  # Spread over two days: the owner was told that the call is gone, and nothing
  # else would delete these copies later.
  retry_on TelnyxRecordings::Error, wait: :polynomially_longer, attempts: 16 do |job, error|
    Rails.logger.error("DeleteTelnyxRecordingsJob gave up on #{job.arguments.first}: #{error.message}")
    Sentry.capture_exception(error) if defined?(Sentry)
  end

  def perform(call_control_id)
    # Queued before the row is deleted, which then did not happen.
    return if Call.exists?(call_control_id: call_control_id)
    # A download that was running when the call was deleted has put the file back.
    CallEraser.delete_audio(call_control_id)
    TelnyxRecordings.delete_for(call_control_id)
  end
end
