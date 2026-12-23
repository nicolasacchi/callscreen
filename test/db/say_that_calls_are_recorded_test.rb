require "test_helper"
require Rails.root.join("db/migrate/20261222000010_say_that_calls_are_recorded")

class SayThatCallsAreRecordedTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  TEXTS = SayThatCallsAreRecorded::TEXTS

  setup do
    TEXTS.each do |slug, texts|
      shared(slug).update_columns(text_it: texts[:text_it][0], text_en: texts[:text_en][0], render_status: "rendered")
    end
  end

  test "installed defaults get the new text and are rendered again" do
    tenants(:default).update_columns(voice_clone_rendered_at: Time.current)
    ids = TEXTS.keys.map { |slug| shared(slug).id }

    migrate(:up)

    TEXTS.each_key do |slug|
      phrase = shared(slug)
      assert_equal GreetingCatalog.text_for(slug, language: "it"), phrase.text_it, slug
      assert_equal GreetingCatalog.text_for(slug, language: "en"), phrase.text_en, slug
      assert_equal "pending", phrase.render_status, slug
    end
    rendered = enqueued_jobs.select { |j| j["job_class"] == "PhraseRenderJob" }.map { |j| j["arguments"].first }
    assert_equal ids.sort, rendered.sort
    assert_enqueued_with(job: VoiceCloneRenderJob, args: [ tenants(:default).id ])
  end

  test "a text the operator edited is left alone" do
    shared("informal_tu").update_columns(text_it: "Testo mio.")

    migrate(:up)

    phrase = shared("informal_tu")
    assert_equal "Testo mio.", phrase.text_it
    assert_includes phrase.text_en, "This call is recorded."
  end

  test "a second run changes nothing and renders nothing" do
    migrate(:up)
    clear_enqueued_jobs

    assert_no_enqueued_jobs { migrate(:up) }
  end

  test "down restores the old text" do
    migrate(:up)
    migrate(:down)

    assert_equal TEXTS["warm"][:text_it][0], shared("warm").text_it
  end

  private

  def shared(slug) = Phrase.find_by!(tenant_id: nil, slug: slug)

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { SayThatCallsAreRecorded.new.public_send(direction) }
  end
end
