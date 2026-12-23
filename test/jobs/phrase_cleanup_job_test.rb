require "test_helper"

class PhraseCleanupJobTest < ActiveJob::TestCase
  teardown do
    FileUtils.rm_rf(GreetingsStorage::ROOT.join("orphan_slug"))
    FileUtils.rm_rf(GreetingsStorage::ROOT.join(phrases(:informal_tu).slug))
  end

  test "removes the greeting dir under GreetingsStorage::ROOT when no phrase owns the slug" do
    dir = GreetingsStorage::ROOT.join("orphan_slug")
    FileUtils.mkdir_p(dir)
    File.binwrite(dir.join("natural.wav"), "RIFF")

    PhraseCleanupJob.perform_now("orphan_slug")
    refute dir.exist?
  end

  test "keeps the dir when a phrase still owns the slug (race-safety)" do
    slug = phrases(:informal_tu).slug
    dir = GreetingsStorage::ROOT.join(slug)
    FileUtils.mkdir_p(dir)

    PhraseCleanupJob.perform_now(slug)
    assert dir.exist?
  end

  test "ignores unsafe slugs" do
    assert_nothing_raised { PhraseCleanupJob.perform_now("../informal_tu") }
  end
end
