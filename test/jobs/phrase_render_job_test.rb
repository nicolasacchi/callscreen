require "test_helper"

class PhraseRenderJobTest < ActiveJob::TestCase
  setup do
    @tenant = tenants(:default)
    @tenant.update!(greeting_voice: "im_nicola",
                    voice_rotation_voices: "if_sara,im_nicola",
                    voice_clone_active: false)
  end

  # Audio left behind would be picked up by tests that expect the TTS fallback.
  teardown { FileUtils.rm_rf(GreetingsStorage::ROOT) }

  test "renders the voice an English caller will actually hear, and nothing the TTS cannot produce" do
    @tenant.update!(greeting_voice: "alice", voice_rotation_voices: "im_nicola")
    phrase = Phrase.create!(tenant: @tenant, slug: "render_pairs", label: "Pairs", kind: "user", text_it: "ciao", text_en: "hi")
    phrase.update_columns(render_status: "pending")

    PhraseRenderJob.new.perform(phrase.id)

    assert GreetingsStorage.path_for("render_pairs", "im_nicola", "natural").exist?
    assert GreetingsStorage.path_for("render_pairs", "am_michael", "natural").exist?, "the English counterpart of im_nicola"
    refute GreetingsStorage.path_for("render_pairs", "alice", "natural").exist?, "alice is a Telnyx voice, not a file"
  end

  test "a tenant who changes voice gets their own phrases rendered for it" do
    phrase = Phrase.create!(tenant: @tenant, slug: "rerender_me", label: "Again", kind: "user", text_it: "ciao")
    phrase.update_columns(render_status: "rendered")

    assert_enqueued_with(job: PhraseRenderJob, args: [ phrase.id ]) do
      @tenant.update!(greeting_voice: "if_sara")
    end
    assert_no_enqueued_jobs only: PhraseRenderJob do
      @tenant.update!(name: "Unrelated change")
    end
  end

  test "uses :rendering queue" do
    assert_equal "rendering", PhraseRenderJob.new.queue_name
  end

  test "happy path: status flips pending → rendered" do
    p = phrases(:informal_tu)
    p.update_columns(render_status: "pending")
    PhraseRenderJob.perform_now(p.id)
    assert_equal "rendered", p.reload.render_status
    assert p.last_rendered_at
  end

  test "a phrase with audio stays selectable while it is rendered again" do
    phrase = rendered_phrase("again_ok")
    phrase.update_columns(last_render_error: "previous problem")
    during = []

    render_with(phrase) { during << Phrase.rendered.exists?(phrase.id) }

    assert_equal [ true ], during.uniq
    phrase.reload
    assert_equal "rendered", phrase.render_status
    assert_nil phrase.last_render_error
  end

  test "a phrase with audio stays selectable when rendering it again fails, with the error recorded" do
    phrase = rendered_phrase("again_fails")

    assert_raises(RuntimeError) { render_with(phrase) { raise "no TTS" } }
    assert_equal [ "rendered", "RuntimeError: no TTS" ], phrase.reload.values_at(:render_status, :last_render_error)

    PhraseRenderJob.record_failure(phrase.id, RuntimeError.new("gave up"))
    assert_equal [ "rendered", "RuntimeError: gave up" ], phrase.reload.values_at(:render_status, :last_render_error)
  end

  test "a phrase whose text changed is out of the pools until the new text is rendered" do
    phrase = rendered_phrase("new_text")
    phrase.update!(text_it: "testo nuovo")
    during = []

    assert_raises(RuntimeError) do
      render_with(phrase) do
        during << Phrase.rendered.exists?(phrase.id)
        raise "no TTS"
      end
    end

    assert_equal [ false ], during
    assert_equal "failed", phrase.reload.render_status
  end

  test "a text edited during a render is not marked rendered by it" do
    [ "rendered", "pending" ].each do |status_before|
      phrase = rendered_phrase("edited_#{status_before}")
      phrase.update_columns(render_status: status_before)

      render_with(phrase) { Phrase.find(phrase.id).update!(text_it: "testo nuovo") }

      assert_equal "pending", phrase.reload.render_status, "started as #{status_before}"
    end
  end

  test "a new text removes the audio of voices no longer in use, which still says the old one" do
    phrase = rendered_phrase("stale_voice")
    stale  = GreetingsStorage.path_for(phrase.slug, "cb_it", "natural")
    shared = GreetingsStorage.path_for("informal_tu", "cb_it", "natural")
    [ stale, shared ].each do |path|
      FileUtils.mkdir_p(path.dirname)
      File.binwrite(path, "RIFF old words")
    end

    PhraseRenderJob.new.perform(phrase.id)
    assert stale.exist?, "same text: the file is still right"

    phrase.update!(text_it: "testo nuovo")
    PhraseRenderJob.new.perform(phrase.id)
    refute stale.exist?
    assert GreetingsStorage.path_for(phrase.slug, "im_nicola", "natural").exist?

    PhraseRenderJob.new.perform(phrases(:informal_tu).id)
    assert shared.exist?, "same text: the file is still right"
    # What a migration that rewrites a catalog text leaves behind.
    phrases(:informal_tu).update_columns(text_it: "Testo nuovo", render_status: "pending")
    PhraseRenderJob.new.perform(phrases(:informal_tu).id)
    refute shared.exist?
  end

  test "a voice nobody used before gets the shared phrases too, unless their audio is there" do
    shared = phrases(:informal_tu)
    %w[cb_it cb_en].each do |voice|
      path = GreetingsStorage.path_for(shared.slug, voice, "natural")
      FileUtils.mkdir_p(path.dirname)
      File.binwrite(path, "RIFF")
    end

    clear_enqueued_jobs
    @tenant.update!(greeting_voice: "cb_it", voice_rotation_voices: "")

    rendered = enqueued_jobs.select { |job| job["job_class"] == "PhraseRenderJob" }.map { |job| job["arguments"].first }
    refute_includes rendered, shared.id
    assert_includes rendered, phrases(:voicemail_prompt).id
  end

  test "a phrase with audio stays rendered when the tenant switches to a voice that needs no files" do
    phrase = rendered_phrase("no_files")
    @tenant.update!(greeting_voice: "", voice_rotation_voices: "")

    PhraseRenderJob.new.perform(phrase.id)

    assert_equal "rendered", phrase.reload.render_status
  end

  test "voice argument restricts to one voice" do
    p = Phrase.create!(tenant: @tenant, slug: "render_voice_arg",
                       label: "X", kind: "user", text_it: "x")
    PhraseRenderJob.perform_now(p.id, voice: "im_nicola")
    assert_equal "rendered", p.reload.render_status
  end

  test "no active voices → defers (status remains pending)" do
    @tenant.update!(greeting_voice: "", voice_rotation_voices: "",
                    voice_clone_active: false)
    p = Phrase.create!(tenant: @tenant, slug: "no_voices_yet",
                       label: "X", kind: "user", text_it: "x")
    p.update_columns(render_status: "pending")  # bypass after_save enqueue
    PhraseRenderJob.perform_now(p.id)
    assert_equal "pending", p.reload.render_status
  end

  test "active voice set excludes cloned voice prefix" do
    # Defense-in-depth: even if a _t* clone dir slips into the list (the
    # Tenant validator now blocks non-owned ones, so bypass it here),
    # active_voices_for must still exclude every _t* entry — clones render
    # via a separate Chatterbox path, not this job.
    @tenant.update_columns(voice_rotation_voices: "im_nicola,_t99,af_heart")
    job = PhraseRenderJob.new
    voices = job.send(:active_voices_for, @tenant)
    refute_includes voices, "_t99"
    assert_includes voices, "im_nicola"
    assert_includes voices, "af_heart"
  end

  test "missing phrase is discarded, not retried" do
    # discard_on ActiveRecord::RecordNotFound swallows the error so the
    # job doesn't raise and doesn't retry. Calling perform_now should be
    # silent.
    assert_nothing_raised do
      PhraseRenderJob.perform_now(999_999_999)
    end
  end

  test "shared (tenant_id: nil) phrase unions all tenants' active voices" do
    other = tenants(:other)
    other.update!(greeting_voice: "am_michael", voice_rotation_voices: "")
    p = phrases(:informal_tu)
    job = PhraseRenderJob.new
    voices = job.send(:voices_for, p)
    assert_includes voices, "im_nicola"
    assert_includes voices, "am_michael"
  end

  private

  def rendered_phrase(slug)
    phrase = Phrase.create!(tenant: @tenant, slug: slug, label: "X", kind: "user", text_it: "ciao")
    phrase.update_columns(render_status: "rendered")
    phrase
  end

  # Runs the job with the block in place of the TTS call.
  def render_with(phrase, &block)
    job = PhraseRenderJob.new
    job.define_singleton_method(:render_one!) { |*| block.call }
    job.perform(phrase.id)
  end
end
