# Deletes the address book app's copy of a call its owner deleted (CallEraser).
class DeleteRailsdavCallJob < ApplicationJob
  class DeliveryError < StandardError; end

  # Nobody waits for it, and :default is for calls.
  queue_as :rendering

  # Two days, like DeleteTelnyxRecordingsJob.
  retry_on DeliveryError, wait: :polynomially_longer, attempts: 16 do |job, error|
    Rails.logger.error("DeleteRailsdavCallJob gave up on #{job.arguments.first}: #{error.message}")
    Sentry.capture_exception(error) if defined?(Sentry)
  end

  def perform(call_sid, username)
    # Queued before the row is deleted, which then did not happen.
    return if Call.exists?(call_sid: call_sid)
    result = RailsdavCallEventEraser.call(call_id: call_sid, username: username)
    raise DeliveryError, result[:error] unless result[:ok]
  end
end
