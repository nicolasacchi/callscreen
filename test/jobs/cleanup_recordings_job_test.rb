require "test_helper"

class CleanupRecordingsJobTest < ActiveJob::TestCase
  setup { @tenant = tenants(:default) }

  test "removes recordings older than auto_delete_days and nullifies path" do
    Setting.set("auto_delete_days", "30")

    old_path = StoragePaths::RECORDINGS.join("old-cleanup-test.wav")
    FileUtils.mkdir_p(old_path.dirname)
    File.binwrite(old_path, "old wav")

    old_call = @tenant.calls.create!(
      call_sid: "old-cleanup-test",
      from_number: "+390000000000",
      status: :completed,
      recording_local_path: old_path.to_s,
      created_at: 60.days.ago
    )

    new_path = StoragePaths::RECORDINGS.join("recent-cleanup-test.wav")
    File.binwrite(new_path, "recent wav")
    new_call = @tenant.calls.create!(
      call_sid: "recent-cleanup-test",
      from_number: "+390000000001",
      status: :completed,
      recording_local_path: new_path.to_s,
      created_at: 5.days.ago
    )

    CleanupRecordingsJob.new.perform

    assert_not File.exist?(old_path), "old recording should have been deleted"
    assert_nil old_call.reload.recording_local_path

    assert File.exist?(new_path), "recent recording should still exist"
    assert_equal new_path.to_s, new_call.reload.recording_local_path
  ensure
    FileUtils.rm_f(old_path) if defined?(old_path)
    FileUtils.rm_f(new_path) if defined?(new_path)
  end

  test "nullifies transcripts and ai_classification past retention (NEW H11 GDPR)" do
    Setting.set("auto_delete_transcripts_days", "30")

    old_call = @tenant.calls.create!(
      call_sid: "old-transcripts-test",
      from_number: "+393339999999",
      status: :completed,
      voicemail_transcript: "old voicemail content",
      screening_transcript: "old screening content",
      ai_classification: { "classification" => "spam", "confidence" => 0.9 },
      created_at: 60.days.ago
    )

    fresh_call = @tenant.calls.create!(
      call_sid: "fresh-transcripts-test",
      from_number: "+393338888888",
      status: :completed,
      voicemail_transcript: "recent voicemail",
      ai_classification: { "classification" => "legit", "confidence" => 0.8 },
      created_at: 5.days.ago
    )

    CleanupRecordingsJob.new.perform

    old_call.reload
    assert_nil old_call.voicemail_transcript
    assert_nil old_call.screening_transcript
    assert_nil old_call.ai_classification

    fresh_call.reload
    assert_equal "recent voicemail", fresh_call.voicemail_transcript
    assert_equal "legit", fresh_call.ai_classification["classification"]
  end

  test "the caller's name and the family member leave the railsdav snapshot with the transcripts; the policy stays" do
    Setting.set("auto_delete_transcripts_days", "30")
    meta = { "policy" => "screen", "contact_id" => 9, "origin" => "caller",
             "name" => "Sedicente Mario", "family_member" => "anna" }
    old_call = @tenant.calls.create!(call_sid: "old-snapshot-test", from_number: "+393339999990",
                                     status: :completed, external_lookup_meta: meta, created_at: 60.days.ago)
    fresh_call = @tenant.calls.create!(call_sid: "fresh-snapshot-test", from_number: "+393338888880",
                                       status: :completed, external_lookup_meta: meta, created_at: 5.days.ago)

    CleanupRecordingsJob.new.perform

    assert_equal({ "policy" => "screen", "contact_id" => 9, "origin" => "caller" }, old_call.reload.external_lookup_meta)
    assert_equal meta, fresh_call.reload.external_lookup_meta
  end

  test "a kept call keeps its audio and transcripts until its owner stops keeping it" do
    path = StoragePaths::RECORDINGS.join("kept-cleanup-test.wav")
    File.binwrite(path, "wav")
    File.utime(60.days.ago.to_time, 60.days.ago.to_time, path)
    call = @tenant.calls.create!(
      call_sid: "kept-cleanup-test", from_number: "+393339999991", status: :completed,
      recording_local_path: path.to_s, screening_transcript: "Sono la nonna", voicemail_transcript: "Sono la nonna",
      ai_classification: { "summary" => "Saluta" }, external_lookup_meta: { "name" => "Nonna" },
      created_at: 60.days.ago, kept_at: 59.days.ago
    )
    before = call.reload.attributes

    CleanupRecordingsJob.new.perform
    assert_equal before, call.reload.attributes
    assert path.exist?

    call.update!(kept_at: nil)
    CleanupRecordingsJob.new.perform
    refute path.exist?
    assert_equal [ nil, nil, nil, nil ],
                 call.reload.values_at(:recording_local_path, :screening_transcript, :voicemail_transcript, :ai_classification)
  end

  test "the announced day is that of the first nightly run past the limit" do
    travel_to Time.utc(2026, 1, 20, 12) do
      day = ->(created_at) { CleanupRecordingsJob.deletion_date(Call.new(created_at: created_at), "auto_delete_days") }
      assert_equal Date.new(2026, 2, 10), day.(Time.utc(2026, 1, 10, 12))
      # 02:30 in Rome: the run at three o'clock of the same night finds it.
      assert_equal Date.new(2026, 2, 9), day.(Time.utc(2026, 1, 10, 1, 30))
      # Long past the limit, because it was kept until now.
      assert_equal Date.new(2026, 1, 21), day.(Time.utc(2025, 6, 1))
    end
  end

  test "cost columns survive transcript nullification" do
    Setting.set("auto_delete_transcripts_days", "30")

    old_call = @tenant.calls.create!(
      call_sid: "old-cost-survives",
      from_number: "+393337777777",
      status: :completed,
      voicemail_transcript: "old",
      screening_transcript: "old",
      ai_classification: { "classification" => "spam", "confidence" => 0.9 },
      ai_classification_source: "llm",
      moonshot_tokens_in: 412, moonshot_tokens_out: 64,
      moonshot_cost_usd: 0.000208,
      telnyx_cost_usd: 0.0014,
      billable_seconds: 12,
      created_at: 60.days.ago
    )

    CleanupRecordingsJob.new.perform

    old_call.reload
    assert_nil old_call.ai_classification
    # Persisted cost numbers must not be touched — that's the whole point.
    assert_equal "llm", old_call.ai_classification_source
    assert_equal 412, old_call.moonshot_tokens_in
    assert_in_delta 0.000208, old_call.moonshot_cost_usd.to_f, 1e-9
    assert_in_delta 0.0014, old_call.telnyx_cost_usd.to_f, 1e-9
    assert_equal 12, old_call.billable_seconds
  end

  test "sweeps orphan recordings older than retention, keeps referenced + recent files" do
    Setting.set("auto_delete_days", "30")
    dir = StoragePaths::RECORDINGS
    FileUtils.mkdir_p(dir)
    orphan_old    = dir.join("orphan-old-sweep.wav")
    orphan_recent = dir.join("orphan-recent-sweep.wav")
    referenced    = dir.join("referenced-sweep.wav")
    [ orphan_old, orphan_recent, referenced ].each { |f| File.binwrite(f, "wav") }
    File.utime(40.days.ago.to_time, 40.days.ago.to_time, orphan_old)
    @tenant.calls.create!(call_sid: "ref-sweep-1", from_number: "+390000000009",
                          status: :completed, recording_local_path: referenced.to_s,
                          created_at: 5.days.ago)

    CleanupRecordingsJob.new.perform

    assert_not File.exist?(orphan_old), "old orphan should be swept"
    assert File.exist?(orphan_recent), "recent orphan should be kept"
    assert File.exist?(referenced), "referenced recording should be kept"
  ensure
    [ orphan_old, orphan_recent, referenced ].each { |f| FileUtils.rm_f(f) if f }
  end

  test "prunes rejected-at-initiated calls past retention; keeps recorded, legit, and recent rows" do
    Setting.set("auto_delete_transcripts_days", "30")

    @tenant.calls.create!(
      call_sid: "prune-rejected-old", from_number: "+393300000001",
      status: :spam, ai_classification_source: "rule", created_at: 60.days.ago
    )
    recorded_spam = @tenant.calls.create!(
      call_sid: "prune-llm-old", from_number: "+393300000002",
      status: :spam, ai_classification_source: "llm",
      recording_url: "https://api.telnyx.com/v2/recordings/kept.wav", created_at: 60.days.ago
    )
    legit = @tenant.calls.create!(
      call_sid: "prune-legit-old", from_number: "+393300000003",
      status: :legit, created_at: 60.days.ago
    )
    recent = @tenant.calls.create!(
      call_sid: "prune-rejected-recent", from_number: "+393300000004",
      status: :spam, ai_classification_source: "rate_limit", created_at: 5.days.ago
    )

    CleanupRecordingsJob.new.perform

    assert_nil Call.find_by(call_sid: "prune-rejected-old"), "old rejected call should be pruned"
    assert recorded_spam.reload.present?, "LLM-classified spam call keeps its row"
    assert legit.reload.present?, "legit call history is retained"
    assert recent.reload.present?, "rejected call inside the retention window is kept"
  end

  test "prunes auto-created contacts with no calls left; keeps curated + in-use contacts" do
    junk      = @tenant.contacts.create!(phone: "+393300000010")
    named     = @tenant.contacts.create!(phone: "+393300000011", name: "Mario")
    blocked   = @tenant.contacts.create!(phone: "+393300000012", blacklisted: true)
    english   = @tenant.contacts.create!(phone: "+393300000014", language: "en")
    with_call = @tenant.contacts.create!(phone: "+393300000013")
    @tenant.calls.create!(call_sid: "prune-keep-call", from_number: with_call.phone,
                          contact: with_call, status: :screening)

    CleanupRecordingsJob.new.perform

    assert_nil Contact.find_by(phone: junk.phone), "auto-created contact with zero calls should be pruned"
    assert named.reload.present?, "named (curated) contact is kept"
    assert blocked.reload.present?, "blacklisted contact is kept"
    assert Contact.exists?(english.id), "contact with a forced language is kept"
    assert with_call.reload.present?, "contact with calls is kept"
  end

  test "scrubs caller phone numbers from audit-log metadata past retention" do
    Setting.set("auto_delete_transcripts_days", "30")
    old_log = AuditLog.create!(action: "mark_spam", tenant: @tenant,
                               subject_type: "Call", subject_id: 1,
                               metadata: { "source" => "ntfy", "from" => "+393331112222" },
                               created_at: 60.days.ago)
    fresh_log = AuditLog.create!(action: "mark_spam", tenant: @tenant,
                                 subject_type: "Call", subject_id: 2,
                                 metadata: { "from" => "+393334445555" },
                                 created_at: 2.days.ago)

    CleanupRecordingsJob.new.perform

    old_log.reload
    assert_nil old_log.metadata["from"], "stale caller number should be scrubbed"
    assert_equal "ntfy", old_log.metadata["source"], "non-PII metadata kept"
    assert_equal "+393334445555", fresh_log.reload.metadata["from"], "recent log untouched"
  end
end
