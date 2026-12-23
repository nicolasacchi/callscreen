require "set"

class CleanupRecordingsJob < ApplicationJob
  # Runs on :rendering (not :default) so its row-by-row file deletes don't tie
  # up a call-processing worker thread during the nightly run.
  queue_as :rendering

  # Spam sources that reject at call.initiated, before any recording exists.
  REJECTED_AT_INITIATED_SOURCES = %w[rate_limit blacklist rule railsdav spam_db_global].freeze

  # Retention windows (both Settings, default 30 days):
  #  - audio recordings          → auto_delete_days
  #  - transcripts + ai_class.   → auto_delete_transcripts_days
  #  - rejected-at-initiated Calls → auto_delete_transcripts_days
  # Operator-curated Contacts (named / whitelisted / blacklisted) and their
  # phone numbers are kept indefinitely so blacklist/whitelist decisions keep
  # working across cleanup runs; auto-created Contacts left with zero calls
  # and no operator data are pruned. Stale caller numbers in audit-log
  # metadata are scrubbed past the transcript window.
  # A call its owner keeps (kept_at) is left alone for as long as it is kept.
  def perform
    delete_audio_recordings
    nullify_transcripts
    sweep_orphan_recordings
    prune_rejected_calls
    prune_orphan_contacts
    scrub_audit_pii
  end

  # When the nightly run starts (config/recurring.yml).
  RUN_HOUR = 3
  RUN_ZONE = "Europe/Rome".freeze

  def self.retention_days(key)
    days = Setting.get(key).to_i
    days.positive? ? days : 30
  end

  # The day of the first run that finds the call past the retention window `key`.
  def self.deletion_date(call, key)
    due = [ call.created_at + retention_days(key).days, Time.current ].max.in_time_zone(RUN_ZONE)
    due.hour < RUN_HOUR ? due.to_date : due.to_date + 1
  end

  private

  def retention_days(key) = self.class.retention_days(key)

  def delete_audio_recordings
    cutoff = retention_days("auto_delete_days").days.ago
    ids = []
    Call.where(created_at: ..cutoff, kept_at: nil).where.not(recording_local_path: nil)
        .select(:id, :recording_local_path).find_each do |call|
      FileUtils.rm_f(call.recording_local_path)
      ids << call.id
    end
    # One UPDATE instead of one-per-row, to minimise SQLite write churn.
    Call.where(id: ids).update_all(recording_local_path: nil) if ids.any?
  end

  def nullify_transcripts
    cutoff = retention_days("auto_delete_transcripts_days").days.ago
    Call.where(created_at: ..cutoff, kept_at: nil)
        .where("voicemail_transcript IS NOT NULL OR screening_transcript IS NOT NULL OR ai_classification IS NOT NULL")
        .in_batches.update_all(
          voicemail_transcript: nil,
          screening_transcript: nil,
          ai_classification: nil
        )
    # The railsdav snapshot keeps the policy that explains the routing, but the
    # caller's name and the family member's username are personal data with
    # the same lifetime as the transcript they came with.
    Call.where(created_at: ..cutoff, kept_at: nil)
        .where("json_extract(external_lookup_meta, '$.name') IS NOT NULL " \
               "OR json_extract(external_lookup_meta, '$.family_member') IS NOT NULL")
        .in_batches.update_all("external_lookup_meta = json_remove(external_lookup_meta, '$.name', '$.family_member')")
  end

  # Reclaim WAVs on disk that no Call references — e.g. a Call destroyed before
  # its recording, or a job that died after fetch before persisting the path.
  # Bounded by the audio-retention window so in-flight downloads (seconds old)
  # are never touched. Without this, orphaned caller audio (personal data)
  # could linger indefinitely, defeating the stated retention (OPS-7).
  def sweep_orphan_recordings
    cutoff = retention_days("auto_delete_days").days.ago
    dir = StoragePaths::RECORDINGS
    return unless dir.exist?
    known = Call.where.not(recording_local_path: nil).pluck(:recording_local_path).to_set
    Dir.glob(dir.join("*.wav")).each do |path|
      next if known.include?(path)
      next unless File.mtime(path) < cutoff
      FileUtils.rm_f(path)
      Rails.logger.info("CleanupRecordingsJob: removed orphan recording #{File.basename(path)}")
    end
  end

  # Calls rejected at call.initiated (rate limit, blacklist, rule, railsdav
  # block, global spam DB) never produce a recording or transcript — past the
  # transcript-retention window the row is pure growth from robodialer
  # traffic. Screened/legit calls keep their rows (billing + audit trail)
  # even after audio/transcripts are scrubbed. destroy! (not delete_all)
  # keeps the Contact#calls_count counter cache accurate.
  def prune_rejected_calls
    cutoff = retention_days("auto_delete_transcripts_days").days.ago
    Call.where(created_at: ..cutoff, status: :spam, kept_at: nil,
               ai_classification_source: REJECTED_AT_INITIATED_SOURCES,
               recording_local_path: nil, recording_url: nil)
        .find_each(&:destroy!)
  end

  # Auto-created Contacts whose calls are all gone (e.g. pruned above, or the
  # rejected-call path that never creates one anymore) and that carry no
  # operator data — no name, no notes, no forced language, no tags/phrases, no
  # list membership — are pure growth; drop them. Curated contacts are kept so
  # blacklist / whitelist decisions survive across cleanup runs.
  def prune_orphan_contacts
    Contact.where.missing(:calls, :contact_tags, :contact_phrases)
           .where(whitelisted: false, blacklisted: false,
                  name: [ nil, "" ], notes: [ nil, "" ], language: nil)
           .find_each(&:destroy!)
  end

  # Audit logs are an immutable trail kept indefinitely, but they should not
  # retain caller phone numbers past the transcript-retention window (DM-6).
  def scrub_audit_pii
    cutoff = retention_days("auto_delete_transcripts_days").days.ago
    AuditLog.where(created_at: ..cutoff)
            .where("metadata LIKE ?", "%from%")
            .find_each do |log|
      meta = log.metadata
      next unless meta.is_a?(Hash) && (meta.key?("from") || meta.key?("from_number"))
      log.update_columns(metadata: meta.except("from", "from_number"))
    end
  end
end
