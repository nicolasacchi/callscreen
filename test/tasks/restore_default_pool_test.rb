require "test_helper"
require "rake"

class RestoreDefaultPoolTest < ActiveSupport::TestCase
  POOL = %w[warm direct brief_tu].freeze

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("callscreen:restore_default_pool")
    @tenant = tenants(:other)
    @tenant.update_columns(greeting_variant: "informal_tu")
    @clock = 60.days.ago
  end

  test "the pool is rebuilt in rotation order, without the fallback greeting heard since the loss" do
    play(POOL * 4)
    play([ "informal_tu" ] * 10)

    out = run_task
    assert_empty pool
    assert_includes out, "3 phrases to restore, nothing written"

    run_task(apply: "1")
    assert_equal POOL, pool
  end

  test "the fallback greeting is restored when it was in the pool itself" do
    play((POOL + [ "informal_tu" ]) * 4)
    play([ "informal_tu" ] * 10)
    run_task(apply: "1")
    assert_equal POOL + [ "informal_tu" ], pool
  end

  test "the fallback greeting heard before the pool was first filled does not count either" do
    play([ "informal_tu" ] * 5 + POOL * 3)
    run_task(apply: "1")
    assert_equal POOL, pool
  end

  test "rare phrases, vanished ones and those of another tenant are left out" do
    tenants(:default).phrases.create!(slug: "foreign", label: "x", text_it: "Ciao")
    play(POOL * 3 + %w[foreign vanished] * 3 + %w[apologetic] * 2 + [ "warm" ])
    out = run_task(apply: "1")
    assert_equal POOL, pool
    assert_match(/apologetic: 2 calls, skipped/, out)
    assert_match(/vanished: 3 calls, skipped, no longer exists/, out)
    assert_match(/foreign: 3 calls, skipped, no longer exists/, out)
  end

  test "contacts with phrases of their own, or through a tag, are no evidence" do
    direct = @tenant.contacts.create!(phone: "+393335550101", phrases: [ phrases(:apologetic) ])
    tag = @tenant.tags.create!(name: "family")
    phrases(:formal_lei).tags << tag
    tagged = @tenant.contacts.create!(phone: "+393335550102", tags: [ tag ])
    plain = @tenant.contacts.create!(phone: "+393335550103", tags: [ @tenant.tags.create!(name: "no phrases") ])

    play([ "apologetic" ] * 4, contact: direct)
    play([ "formal_lei" ] * 4, contact: tagged)
    play(POOL * 3, contact: plain)
    run_task(apply: "1")
    assert_equal POOL, pool
  end

  test "a pool with anything in it is never touched" do
    @tenant.tenant_phrases.create!(phrase: phrases(:apologetic))
    play(POOL * 4)
    assert_match(/not empty/, run_task(apply: "1"))
    assert_equal [ "apologetic" ], pool
  end

  test "nothing is written when the history shows only the fallback greeting" do
    play([ "informal_tu" ] * 10)
    assert_match(/shows no pool/, run_task(apply: "1"))
    assert_empty pool
  end

  test "a missing or unknown slug stops the task" do
    [ nil, "nobody" ].each do |slug|
      assert_raises(SystemExit) { run_task(slug: slug) }
    end
  end

  private

  def play(slugs, contact: nil)
    slugs.each do |slug|
      @clock += 1.minute
      @tenant.calls.create!(contact: contact, selected_phrase_slug: slug, created_at: @clock)
    end
  end

  def pool
    @tenant.tenant_phrases.reload.sort_by(&:position).map { |row| row.phrase.slug }
  end

  def run_task(apply: nil, slug: @tenant.slug)
    ENV["APPLY"] = apply
    ENV["SLUG"] = slug
    task = Rake::Task["callscreen:restore_default_pool"]
    task.reenable
    capture_io { task.invoke }.first
  ensure
    ENV.delete("APPLY")
    ENV.delete("SLUG")
  end
end
