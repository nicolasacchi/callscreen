# Transcribes recordings whose transcription failed for good, because Whisper was
# down longer than ScreeningJob and TranscribeRecordingJob keep trying. Runs every
# few minutes (config/recurring.yml) and does nothing without such a call.
#
# A transcript that is NULL was never obtained; "" means that nobody spoke.
class LateTranscriptionJob < ApplicationJob
  # On :default, five recordings in a row would hold up the screening of a call.
  queue_as :rendering

  MAX_PER_RUN = 5
  # Per call, counted in Call#routing before each try, so that one which kills
  # the worker counts too.
  MAX_TRIES = 3
  WITHIN = 3.days
  # Without a push by now, the ordinary jobs have long given up on a call.
  GIVEN_UP_AFTER = 1.hour
  # Later than this the owner has listened to the recording, or never will.
  PUSH_WITHIN = 6.hours

  # A call that ended as a message. "failed": the audio arrived after the jobs
  # had given up on it.
  MESSAGE_STATUSES = %w[voicemail completed failed].freeze
  # Whatever verdict the owner gave in the meantime stays.
  STATUSES = [ *MESSAGE_STATUSES, "legit", "uncertain" ].freeze

  TRIES_SQL = "COALESCE(json_extract(calls.routing, '$.late_transcription_tries'), 0)".freeze

  def perform
    ids = waiting.order(Arel.sql("#{TRIES_SQL}, calls.created_at DESC"))
                 .pluck(:id, :recording_local_path)
                 .lazy.select { |_id, path| File.size?(path) }.first(MAX_PER_RUN).map(&:first)
    # An outage must not use up the tries.
    return if ids.empty? || !WhisperClient.available?

    ids.each do |id|
      # Asked again: the calls before this one may have taken minutes.
      call = waiting.find_by(id: id)
      transcribe(call) if call
    end
  rescue WhisperClient::TransportError => e
    # The other calls would fare no better. This one is tried last next time.
    Rails.logger.warn("LateTranscriptionJob: stopped, Whisper is not working: #{e.message}")
  end

  private

  def waiting
    calls = Call.where(status: STATUSES, voicemail_transcript: nil, screening_transcript: nil)
                .where.not(recording_local_path: nil).where.not(routing: nil)
                .where(created_at: oldest..)
                .where("#{TRIES_SQL} < ?", MAX_TRIES)
    # The push goes out when the ordinary jobs are done with a call.
    calls.where.not(notified_at: nil).or(calls.where(created_at: ..GIVEN_UP_AFTER.ago))
  end

  # CleanupRecordingsJob also leaves NULL behind: what it deleted must not come
  # back.
  def oldest
    kept_days = Setting.get("auto_delete_transcripts_days").to_i
    [ WITHIN, (kept_days.days if kept_days.positive?) ].compact.min.ago
  end

  def transcribe(call)
    call.update!(routing: call.routing.to_h.merge("late_transcription_tries" => call.late_transcription_tries + 1))
    heard = WhisperClient.transcribe_call(call, call.recording_local_path)
    attributes = words(call, heard).merge(summary(call, heard.text))

    # The owner may have handled, judged or deleted the call while this ran.
    call.reload
    if MESSAGE_STATUSES.include?(call.status)
      attributes[:status] = heard.text.blank? ? :unknown : :completed
    end
    push = push?(call, heard.text)
    # Gives back the claim of the push that had no text, for one more.
    attributes[:notified_at] = nil if push
    call.update!(attributes)
    NotifyJob.perform_later(call.id) if push
  rescue ActiveRecord::RecordNotFound
    Rails.logger.info("LateTranscriptionJob: call #{call.id} was deleted meanwhile")
  end

  def words(call, heard)
    words = { voicemail_transcript: heard.text, detected_language: heard.language }
    words[:screening_transcript] = heard.text if screened?(call)
    words
  end

  # What people the owner let through say stays in the house and never goes to
  # OpenRouter: only the owner may change that.
  def summary(call, text)
    return {} if text.blank? || !screened?(call)
    result = CallClassification.for(call, text)
    # The verdict is shown on the call page, but does not turn a message the owner
    # was told about into spam.
    result["error"] ? {} : CallClassification.attributes(result)
  end

  def screened?(call)
    call.routing_disposition == "screen"
  end

  # Every push about these calls so far said that the text (or the whole message)
  # was missing.
  def push?(call, text)
    text.present? && !call.spam? && call.handled_at.nil? && call.created_at > PUSH_WITHIN.ago
  end
end
