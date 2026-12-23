require "test_helper"
require_relative "greeting_audio_helper"

class PhraseRenderJobTest < ActiveJob::TestCase
  include GreetingAudioHelper

  GREETING = "Ciao, sono impegnato e ti richiamo dopo pranzo.".freeze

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

  test "a Chatterbox file with invented words is rendered again with another seed, the good one is not" do
    phrase = chatterbox_phrase("second_take")
    stub_whisper

    seeds = render_takes(phrase, { natural: [ "#{GREETING} Grazie mille.", GREETING ], slow: [ GREETING ] })

    assert_equal 2, seeds[:natural].uniq.size
    assert_equal 1, seeds[:slow].size
    assert_says GREETING, chatterbox_file(phrase, :natural)
    assert_equal [ "rendered", nil ], phrase.reload.values_at(:render_status, :last_render_error)
  end

  test "when no take passes, the best one is used and the phrase says which file to listen to" do
    phrase = chatterbox_phrase("best_take")
    stub_whisper

    seeds = render_takes(phrase, { slow: [ GREETING ], natural: [
      "#{GREETING} Grazie mille a tutti quanti.", "#{GREETING} Grazie.", "#{GREETING} Grazie mille a tutti."
    ] })

    assert_equal 3, seeds[:natural].size
    assert_says "#{GREETING} Grazie.", chatterbox_file(phrase, :natural)
    assert_equal %w[natural.wav slow.wav], chatterbox_file(phrase, :natural).dirname.children.map { |f| f.basename.to_s }.sort
    phrase.reload
    assert_equal "rendered", phrase.render_status
    assert_equal [ "cb_it/natural" ], GreetingWarning.files(phrase.last_render_error)
  end

  test "when no take passes, the previous file of the same text stays" do
    phrase = chatterbox_phrase("keep_previous")
    phrase.update_columns(render_status: "rendered")
    put_audio(chatterbox_file(phrase, :natural), GREETING)
    stub_whisper

    render_takes(phrase, { natural: [ "#{GREETING} Grazie." ] * 3, slow: [ GREETING ] })

    assert_says GREETING, chatterbox_file(phrase, :natural)
    assert_equal [ "cb_it/natural" ], GreetingWarning.files(phrase.reload.last_render_error)
  end

  test "when no take passes, the previous file of another text does not stay" do
    phrase = chatterbox_phrase("old_words")
    put_audio(chatterbox_file(phrase, :natural), "Buongiorno.")
    stub_whisper

    render_takes(phrase, { natural: [ "#{GREETING} Grazie." ] * 3, slow: [ GREETING ] })

    assert_says "#{GREETING} Grazie.", chatterbox_file(phrase, :natural)
  end

  test "a later take that cannot be rendered does not lose the first" do
    phrase = chatterbox_phrase("no_second_take")
    stub_whisper

    render_takes(phrase, { natural: [ "#{GREETING} Grazie.", RuntimeError.new("no TTS") ], slow: [ GREETING ] })

    assert_says "#{GREETING} Grazie.", chatterbox_file(phrase, :natural)
    assert_equal "rendered", phrase.reload.render_status
  end

  test "a retry keeps the file that passed before the failure" do
    phrase = chatterbox_phrase("keep_accepted")
    stub_whisper
    job = PhraseRenderJob.new(phrase.id, voice: "cb_it")
    assert_raises(RuntimeError) do
      render_takes(phrase, { natural: [ GREETING ], slow: [ RuntimeError.new("no TTS") ] }, job: job)
    end

    seeds = render_takes(phrase, { natural: [ "#{GREETING} Grazie." ] * 3, slow: [ GREETING ] }, job: retry_of(job))

    assert_equal [ :slow ], seeds.keys
    assert_says GREETING, chatterbox_file(phrase, :natural)
    assert_equal [ "rendered", nil ], phrase.reload.values_at(:render_status, :last_render_error)
  end

  test "a retry renders again a file accepted for another text, or replaced since" do
    stub_whisper
    changes = {
      "new_words" => ->(phrase) { phrase.update!(text_it: "Buongiorno, lasciate un messaggio.") },
      "new_file"  => ->(phrase) { put_audio(chatterbox_file(phrase, :natural), "Buonasera a tutti.") }
    }
    changes.each do |slug, change|
      phrase = chatterbox_phrase(slug)
      job = PhraseRenderJob.new(phrase.id, voice: "cb_it")
      assert_raises(RuntimeError) do
        render_takes(phrase, { natural: [ GREETING ], slow: [ RuntimeError.new("no TTS") ] }, job: job)
      end
      change.call(phrase)

      render_takes(phrase, { natural: [ phrase.text_it ], slow: [ phrase.text_it ] }, job: retry_of(job))

      assert_says phrase.text_it, chatterbox_file(phrase, :natural)
    end
  end

  test "with Whisper down the first take is used, without a warning" do
    phrase = chatterbox_phrase("whisper_down")
    stub_request(:post, WHISPER_URL).to_timeout

    seeds = render_takes(phrase, { natural: [ "Qualcosa." ], slow: [ "Qualcosa." ] })

    assert_equal [ 1, 1 ], seeds.values.map(&:size)
    assert_equal [ "rendered", nil ], phrase.reload.values_at(:render_status, :last_render_error)
  end

  test "Kokoro files are not checked, and what is known of the cloned voice stays" do
    phrase = rendered_phrase("kokoro_only")
    warning = GreetingWarning.message([ "cb_it/slow", "#{@tenant.cloned_voice_dir}/natural" ])
    phrase.update_columns(last_render_error: warning)

    PhraseRenderJob.new.perform(phrase.id)

    assert_not_requested :post, WHISPER_URL
    assert_equal [ "#{@tenant.cloned_voice_dir}/natural" ], GreetingWarning.files(phrase.reload.last_render_error)
  end

  private

  def chatterbox_phrase(slug)
    Phrase.create!(tenant: @tenant, slug: slug, label: "X", kind: "user", text_it: GREETING)
  end

  def chatterbox_file(phrase, tone)
    GreetingsStorage.path_for(phrase.slug, "cb_it", tone)
  end

  # Runs the job for cb_it with what each take of each tone says, or raises.
  # Returns the seeds used per tone.
  def render_takes(phrase, takes, job: PhraseRenderJob.new)
    seeds = Hash.new { |hash, tone| hash[tone] = [] }
    job.define_singleton_method(:synthesize) do |_phrase, _voice, tone, out, seed: nil|
      seeds[tone.to_sym] << seed
      words = takes.fetch(tone.to_sym).fetch(seeds[tone.to_sym].size - 1)
      raise words if words.is_a?(Exception)
      File.binwrite(out, GreetingAudioHelper.audio(words))
    end
    job.perform(phrase.id, voice: "cb_it")
    seeds
  end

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
