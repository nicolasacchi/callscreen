require "test_helper"
require_relative "greeting_audio_helper"

class VoiceCloneRenderJobTest < ActiveJob::TestCase
  include GreetingAudioHelper

  setup do
    @tenant = tenants(:default)
    @sample_dir = StoragePaths::VOICE_SAMPLES
    FileUtils.mkdir_p(@sample_dir)
    @sample_file = @sample_dir.join("tenant_#{@tenant.id}.wav")
    File.binwrite(@sample_file, "RIFF dummy")
    @tenant.update!(
      voice_sample_path: "tenant_#{@tenant.id}.wav",
      voice_clone_consent_at: Time.current,
      voice_clone_active: false,
      voice_clone_rendered_at: nil
    )
  end

  teardown do
    FileUtils.rm_f(@sample_file)
    FileUtils.rm_rf(GreetingsStorage::ROOT)
  end

  test "logs operator instruction when in-container Chatterbox is unavailable" do
    # In test env there's no .venv/bin/python with chatterbox, so the
    # job naturally falls into the host-driven branch and just logs.
    assert_nothing_raised { VoiceCloneRenderJob.new.perform(@tenant.id) }
    @tenant.reload
    assert_nil @tenant.voice_clone_rendered_at,
               "host-driven mode does NOT mark rendered; the operator does"
  end

  test "no-op when sample file is missing on disk" do
    File.unlink(@sample_file)
    assert_nothing_raised { VoiceCloneRenderJob.new.perform(@tenant.id) }
  end

  test "runs on the rendering queue, never on the one that classifies calls" do
    assert_equal "rendering", VoiceCloneRenderJob.new.queue_name
  end

  test "never starts a render for a sample uploaded without consent" do
    @tenant.update_columns(voice_clone_consent_at: nil)
    job = VoiceCloneRenderJob.new
    # With consent the job would go on to pick a render path; without it, it
    # must stop before even looking for one.
    job.define_singleton_method(:in_container_render_available?) { raise "render path reached without consent" }

    assert_nothing_raised { job.perform(@tenant.id) }
  end

  test "no-op when tenant has no voice_sample_path" do
    @tenant.update_columns(voice_sample_path: nil)
    assert_nothing_raised { VoiceCloneRenderJob.new.perform(@tenant.id) }
  end

  test "discards when tenant id doesn't exist" do
    assert_raises(ActiveRecord::RecordNotFound) do
      VoiceCloneRenderJob.new.perform(999_999)
    end
  end

  test "only the files with invented words are rendered again" do
    stub_whisper
    runs = render do |greeting, run|
      invented = run == 1 && greeting.key == "informal_tu/natural_en"
      invented ? "#{text_of(greeting)} Thank you very much." : text_of(greeting)
    end

    assert_equal 2, runs.size
    assert_equal [ "informal_tu/natural_en" ], runs.last
    assert_says phrases(:informal_tu).text_en, cloned_file("informal_tu", "natural_en")
    assert_says phrases(:informal_tu).text_it, cloned_file("informal_tu", "slow")
    assert @tenant.reload.voice_clone_rendered_at
    assert_empty Phrase.where.not(last_render_error: nil)
    refute GreetingsStorage::ROOT.join(".clone_t#{@tenant.id}").exist?
  end

  test "when no take passes, the best one is used and the phrase says which file to listen to" do
    stub_whisper
    runs = render do |greeting, run|
      extra = { 1 => " Grazie mille a tutti.", 2 => " Grazie.", 3 => " Grazie mille." }[run]
      greeting.key == "informal_tu/natural" ? text_of(greeting) + extra : text_of(greeting)
    end

    assert_equal 3, runs.size
    assert_says "#{phrases(:informal_tu).text_it} Grazie.", cloned_file("informal_tu", "natural")
    assert_equal [ "#{@tenant.cloned_voice_dir}/natural" ],
                 GreetingWarning.files(phrases(:informal_tu).reload.last_render_error)
    assert @tenant.reload.voice_clone_rendered_at
  end

  test "when no take passes, the previous file stays only if it says the current text" do
    @tenant.update_columns(voice_clone_rendered_at: 1.day.ago)
    current = phrases(:informal_tu).text_it
    put_audio(cloned_file("informal_tu", "natural"), current)
    put_audio(cloned_file("informal_tu", "slow"), "Buongiorno, parla la segreteria.")
    stub_whisper

    render do |greeting, _run|
      greeting.key.in?(%w[informal_tu/natural informal_tu/slow]) ? "#{text_of(greeting)} Grazie." : text_of(greeting)
    end

    assert_says current, cloned_file("informal_tu", "natural")
    assert_says "#{current} Grazie.", cloned_file("informal_tu", "slow")
  end

  test "a file of the previous sample never stays" do
    put_audio(cloned_file("informal_tu", "natural"), phrases(:informal_tu).text_it)
    stub_whisper

    render { |greeting, _run| greeting.key == "informal_tu/natural" ? "#{text_of(greeting)} Grazie." : text_of(greeting) }

    assert_says "#{phrases(:informal_tu).text_it} Grazie.", cloned_file("informal_tu", "natural")
  end

  test "a render that stops halfway leaves the finished files in use and is reported" do
    stub_whisper

    assert_raises(RuntimeError) do
      render do |greeting, _run|
        raise "out of memory" if greeting.key == "informal_tu/slow"
        text_of(greeting)
      end
    end

    assert_says phrases(:informal_tu).text_it, cloned_file("informal_tu", "natural")
    refute cloned_file("informal_tu", "slow").exist?
    assert_nil @tenant.reload.voice_clone_rendered_at
  end

  test "a retry keeps the files that passed before the failure" do
    stub_whisper
    job = VoiceCloneRenderJob.new(@tenant.id)
    assert_raises(RuntimeError) do
      render(job) do |greeting, _run|
        raise "out of memory" if greeting.key == "informal_tu/slow"
        text_of(greeting)
      end
    end

    runs = render(retry_of(job)) do |greeting, _run|
      greeting.key == "informal_tu/natural" ? "#{text_of(greeting)} Grazie." : text_of(greeting)
    end

    assert_includes runs.first, "informal_tu/slow"
    refute_includes runs.first, "informal_tu/natural"
    assert_says phrases(:informal_tu).text_it, cloned_file("informal_tu", "natural")
    assert_says phrases(:informal_tu).text_it, cloned_file("informal_tu", "slow")
    assert @tenant.reload.voice_clone_rendered_at
  end

  test "a retry after a new sample was uploaded renders every file" do
    stub_whisper
    job = VoiceCloneRenderJob.new(@tenant.id)
    assert_raises(RuntimeError) do
      render(job) do |greeting, _run|
        raise "out of memory" if greeting.key == "informal_tu/slow"
        text_of(greeting)
      end
    end
    @tenant.update_columns(voice_clone_consent_at: 1.minute.from_now)

    runs = render(retry_of(job)) { |greeting, _run| text_of(greeting) }

    assert_includes runs.first, "informal_tu/natural"
  end

  test "nothing goes into use when the sample is removed during the render" do
    stub_whisper

    render do |greeting, _run|
      @tenant.update_columns(voice_sample_path: nil, voice_clone_consent_at: nil)
      text_of(greeting)
    end

    refute cloned_file("informal_tu", "natural").exist?
    assert_nil @tenant.reload.voice_clone_rendered_at
  end

  private

  def text_of(greeting)
    greeting.phrase.text(greeting.language)
  end

  def cloned_file(slug, tone)
    GreetingsStorage.path_for(slug, @tenant.cloned_voice_dir, tone)
  end

  # Runs the job with the block in place of the TTS: it gets a file to render and
  # the number of the run, and returns what the audio says. Returns the files
  # asked for in each run.
  def render(job = VoiceCloneRenderJob.new, &speech)
    runs = []
    job.define_singleton_method(:in_container_render_available?) { true }
    job.define_singleton_method(:synthesize) do |tenant, _sample, staging, only:, timeout:|
      greetings = only || cloned_greetings(tenant)
      runs << greetings.map(&:key)
      greetings.each do |greeting|
        words = speech.call(greeting, runs.size)
        path = staging.join("#{greeting.key}.wav")
        FileUtils.mkdir_p(path.dirname)
        File.binwrite(path, GreetingAudioHelper.audio(words))
      end
    end
    job.perform(@tenant.id)
    runs
  end
end
