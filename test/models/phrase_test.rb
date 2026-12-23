require "test_helper"

class PhraseTest < ActiveSupport::TestCase
  setup do
    @tenant = tenants(:default)
  end

  test "valid: tenant-owned with both languages" do
    p = Phrase.new(tenant: @tenant, slug: "ti_chiamo_dopo_pranzo",
                   label: "Pomeriggio caldo", kind: "user",
                   text_it: "Ciao, ti chiamo dopo pranzo.",
                   text_en: "Hi, I'll call you back after lunch.")
    assert p.valid?, p.errors.full_messages.to_s
  end

  test "new words remove the tenant's cloned audio, which would still say the old ones" do
    own    = GreetingsStorage.path_for("clone_text", @tenant.cloned_voice_dir, "natural")
    other  = GreetingsStorage.path_for("clone_text", tenants(:other).cloned_voice_dir, "natural")
    normal = GreetingsStorage.path_for("clone_text", "im_nicola", "natural")
    write  = ->(path) { FileUtils.mkdir_p(path.dirname); File.binwrite(path, "RIFF") }
    [ own, other, normal ].each(&write)

    phrase = Phrase.create!(tenant: @tenant, slug: "clone_text", label: "A", kind: "user", text_it: "chiusi")
    refute own.exist?, "left by a deleted phrase with the same slug"

    write.call(own)
    phrase.update!(label: "B")
    assert own.exist?, "same words"

    phrase.update!(text_it: "aperti")
    refute own.exist?
    assert other.exist?
    assert normal.exist?
  ensure
    FileUtils.rm_rf(GreetingsStorage::ROOT.join("clone_text"))
  end

  test "a shared phrase keeps every tenant's cloned audio when its text changes" do
    path = GreetingsStorage.path_for("informal_tu", @tenant.cloned_voice_dir, "natural")
    FileUtils.mkdir_p(path.dirname)
    File.binwrite(path, "RIFF")

    phrases(:informal_tu).update!(text_it: "Ciao")

    assert path.exist?
  ensure
    FileUtils.rm_rf(path.dirname) if path
  end

  test "requires at least one language" do
    p = Phrase.new(tenant: @tenant, slug: "x", label: "X", kind: "user")
    refute p.valid?
    assert p.errors.of_kind?(:base, :text_missing)
  end

  test "slug must match SLUG_FORMAT (no dashes)" do
    p = Phrase.new(tenant: @tenant, slug: "ti-chiamo-dopo", label: "X",
                   kind: "user", text_it: "ciao")
    refute p.valid?
    assert p.errors.of_kind?(:slug, :invalid)
  end

  test "a slug cannot be reused, by the same tenant or by another one" do
    Phrase.create!(tenant: @tenant, slug: "my_slug", label: "A", kind: "user", text_it: "a")
    dup = Phrase.new(tenant: @tenant, slug: "my_slug", label: "B", kind: "user", text_it: "b")
    refute dup.valid?
    # Audio is stored by slug alone, so another tenant's phrase with the same
    # slug would overwrite this one's recording.
    other_t = Phrase.new(tenant: tenants(:other), slug: "my_slug", label: "C", kind: "user", text_it: "c")
    refute other_t.valid?
    assert other_t.errors.of_kind?(:slug, :used_by_another_phrase)
  end

  test "a phrase that already shares its slug with another tenant can still be saved" do
    mine = Phrase.create!(tenant: @tenant, slug: "legacy_slug", label: "A", kind: "user", text_it: "a")
    theirs = Phrase.new(tenant: tenants(:other), slug: "legacy_slug", label: "B", kind: "user", text_it: "b")
    theirs.save!(validate: false)

    mine.update_columns(render_status: "rendered")
    assert mine.update(label: "Renamed"), mine.errors.full_messages.to_s
  end

  test "a tenant's phrase text is capped; catalog text is not" do
    long = "parola " * 200
    user = Phrase.new(tenant: @tenant, slug: "long_user", label: "Long", kind: "user", text_it: long)
    refute user.valid?
    assert user.errors[:text_it].any?

    system = Phrase.new(tenant: nil, slug: "long_system_text", label: "Long", kind: "system", text_it: long)
    system.valid?
    assert_empty system.errors[:text_it]
  end

  test "user phrase cannot use a reserved system slug" do
    p = Phrase.new(tenant: @tenant, slug: "voicemail_prompt",
                   label: "Custom", kind: "user", text_it: "boom")
    refute p.valid?
    assert p.errors.of_kind?(:slug, :reserved_slug)
  end

  test "kind/render_status/time_of_day are inclusion-validated" do
    p = phrases(:informal_tu)
    p.kind = "garbage"
    refute p.valid?
    p.kind = "user"
    p.render_status = "exploded"
    refute p.valid?
    p.render_status = "rendered"
    p.time_of_day = "midnight"
    refute p.valid?
  end

  test "rendered scope filters by status" do
    Phrase.create!(tenant: @tenant, slug: "pending_one", label: "p", kind: "user",
                   text_it: "p", render_status: "pending")
    refute_includes Phrase.rendered.pluck(:slug), "pending_one"
    assert_includes Phrase.rendered.pluck(:slug), "informal_tu"
  end

  test "with_text(lang) requires it/en allowlist" do
    assert_raises(ArgumentError) { Phrase.with_text("fr") }
    assert Phrase.with_text("it").any?
    assert Phrase.with_text("en").any?
  end

  test "with_text(lang) excludes phrases missing that language" do
    p = Phrase.create!(tenant: @tenant, slug: "italian_only",
                       label: "ITA", kind: "user", text_it: "ciao", text_en: nil)
    refute_includes Phrase.with_text("en").pluck(:slug), "italian_only"
    assert_includes Phrase.with_text("it").pluck(:slug), "italian_only"
  end

  test "visible_to scope returns shared + own" do
    p = Phrase.create!(tenant: @tenant, slug: "own_only", label: "X", kind: "user", text_it: "x")
    other = tenants(:other)
    visible_to_other = Phrase.visible_to(other).pluck(:slug)
    refute_includes visible_to_other, "own_only"
    assert_includes visible_to_other, "informal_tu"
  end

  test "text(lang) falls back when target language is missing" do
    p = Phrase.create!(tenant: @tenant, slug: "italian_only_2",
                       label: "X", kind: "user", text_it: "ciao")
    assert_equal "ciao", p.text("en")  # falls back to text_it
    assert_equal "ciao", p.text("it")
  end

  test "system? helper" do
    refute phrases(:informal_tu).system?
    assert phrases(:voicemail_prompt).system?
  end

  test "cannot change kind from system to user on persisted row" do
    sys = phrases(:voicemail_prompt)
    sys.kind = "user"
    refute sys.valid?
    assert sys.errors.of_kind?(:kind, :system_kind_fixed)
  end
end
