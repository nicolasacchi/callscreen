# Deletes one call for good: the audio, the row with its transcripts, and what
# the classifier learned from it. The copies at Telnyx and in the address book
# app are deleted by jobs, which try again when the other side does not answer.
# The jobs are queued before the row goes, so a crash in between loses none of
# them; they do nothing as long as the row is there.
# What stays is one audit row that says that a call was deleted, by whom and
# what it had cost (see ErasedCallCosts), not whose call it was.
class CallEraser
  AUDIT_ACTION = "delete_call".freeze
  # Its recording or its verdict is still on the way.
  UNSETTLED_STATUSES = %w[initiated screening recording].freeze
  # A call that still looks open after this has lost its last event.
  OPEN_AT_MOST = 1.day
  # Long enough for the row to be gone when the jobs look for it, and for a
  # recording or a report of the call that was still under way to arrive.
  COPIES_AFTER = 2.minutes

  # False when the call is still going on; nothing has been deleted then.
  def self.call(call, actor:) = new(call, actor).call

  def self.in_progress?(call)
    return false if call.created_at < OPEN_AT_MOST.ago
    call.flow_state != "done" || UNSETTLED_STATUSES.include?(call.status)
  end

  # The name RecordingDownloader gives the file, whether or not the row knows it.
  def self.delete_audio(call_sid)
    path = File.expand_path("#{call_sid}.wav", StoragePaths::RECORDINGS)
    FileUtils.rm_f(path) if File.dirname(path) == StoragePaths::RECORDINGS.to_s
  end

  def initialize(call, actor)
    @call  = call
    @actor = actor
  end

  def call
    return false if self.class.in_progress?(@call)

    # Outside the transaction: waiting for the queue's database must not keep a
    # webhook from writing.
    delete_copies_later
    return false unless delete_row

    FileUtils.rm_f(@call.recording_local_path) if @call.recording_local_path.present?
    self.class.delete_audio(@call.call_sid)
    true
  end

  private

  def delete_copies_later
    DeleteTelnyxRecordingsJob.set(wait: COPIES_AFTER).perform_later(@call.call_control_id) if @call.call_control_id.present?
    return unless copied_to_railsdav?
    DeleteRailsdavCallJob.set(wait: COPIES_AFTER).perform_later(@call.call_sid, @call.tenant.railsdav_username)
  end

  # Checked again under the lock: a webhook may be moving the call on right now.
  def delete_row
    Call.transaction do
      @call.lock!
      next false if self.class.in_progress?(@call)

      clear_audit_trail
      AuditLog.record(action: AUDIT_ACTION, subject: @call, tenant: @call.tenant, actor: @actor, **cost)
      @call.destroy!
      true
    end
  end

  # The owner's corrections are the classifier's examples; the other entries
  # stay, without the caller.
  def clear_audit_trail
    logs = AuditLog.where(subject_type: "Call", subject_id: @call.id)
    logs.where(action: ClassifierFeedback::CORRECTIONS.keys).delete_all
    logs.find_each { |log| log.update_columns(metadata: (log.metadata || {}).except("from", "from_number", "contact_id")) }
  end

  # The hour is enough for the cost page, and does not single out a call.
  def cost
    { called_at: @call.created_at.utc.beginning_of_hour.iso8601,
      telnyx_cost_usd: @call.telnyx_cost_usd.to_f, moonshot_cost_usd: @call.moonshot_cost_usd.to_f }
  end

  # Withheld numbers are never reported there (RailsdavCallEventJob).
  def copied_to_railsdav?
    @call.listable_number? && RailsdavPolicyClient.available_for?(@call.tenant)
  end
end
