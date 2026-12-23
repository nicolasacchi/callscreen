require "test_helper"

class VoiceRotationTest < ActiveSupport::TestCase
  setup do
    @tenant = tenants(:default)
    @tenant.update!(
      auto_detect_language: true,
      voice_rotation_enabled: true,
      voice_rotation_voices: "if_sara,im_nicola,af_heart",
      voice_rotation_index: 0
    )
  end

  test "voice_rotation_voice_list parses CSV string" do
    assert_equal %w[if_sara im_nicola af_heart], @tenant.voice_rotation_voice_list
  end

  test "voice_rotation_voice_list ignores empty/whitespace entries" do
    @tenant.update_columns(voice_rotation_voices: "if_sara, , im_nicola,, ")
    assert_equal %w[if_sara im_nicola], @tenant.voice_rotation_voice_list
  end

  test "voice_rotation_ready? requires both flag and non-empty list" do
    assert @tenant.voice_rotation_ready?

    @tenant.update_columns(voice_rotation_enabled: false)
    refute @tenant.voice_rotation_ready?

    @tenant.update_columns(voice_rotation_enabled: true, voice_rotation_voices: "")
    refute @tenant.voice_rotation_ready?
  end

  test "callers hear in turn the voices native to their language" do
    @tenant.update_columns(voice_rotation_voices: "if_sara,af_heart,im_nicola,am_michael")

    assert_equal %w[if_sara im_nicola if_sara im_nicola], 4.times.map { voice_for(ITALIAN) }
    assert_equal %w[af_heart am_michael af_heart am_michael], 4.times.map { voice_for(ENGLISH) }
    assert_equal 8, @tenant.reload.voice_rotation_index
  end

  test "each language keeps an even rotation when callers alternate" do
    @tenant.update_columns(voice_rotation_voices: "if_sara,im_nicola,af_heart,am_michael,#{@tenant.cloned_voice_dir}")

    calls = 6.times.map { [ voice_for(ITALIAN), voice_for(ENGLISH) ] }

    assert_equal({ "if_sara" => 2, "im_nicola" => 2, @tenant.cloned_voice_dir => 2 }, calls.map(&:first).tally)
    assert_equal({ "af_heart" => 2, "am_michael" => 2, @tenant.cloned_voice_dir => 2 }, calls.map(&:last).tally)
    assert_equal 12, @tenant.reload.voice_rotation_index
  end

  test "the whole list takes turns when no voice speaks the caller's language" do
    @tenant.update_columns(voice_rotation_voices: "if_sara,im_nicola")
    assert_equal %w[if_sara im_nicola if_sara], 3.times.map { voice_for(ENGLISH) }

    @tenant.update_columns(voice_rotation_voices: "af_heart,am_michael", voice_rotation_index: 0)
    assert_equal %w[af_heart am_michael af_heart], 3.times.map { voice_for(ITALIAN) }
  end

  test "the language set on a contact counts, not the number" do
    contact = @tenant.contacts.create!(phone: ITALIAN, language: "en")
    assert_equal "af_heart", voice_for(ITALIAN, contact: contact)
  end

  test "an empty list gives no voice and leaves the cursor alone" do
    @tenant.update_columns(voice_rotation_voices: "")
    assert_nil voice_for(ITALIAN)
    assert_equal 0, @tenant.reload.voice_rotation_index
  end

  test "voice_rotation_index resets when the list changes via update" do
    # The controller's profile_params resets the index when the voices list
    # changes. Direct model updates don't trigger that — verify the controller
    # behavior in a controller test.
    @tenant.update!(voice_rotation_index: 5)
    @tenant.update!(voice_rotation_voices: "if_sara,im_nicola")
    # Model-level: index NOT reset (controller is responsible for that)
    assert_equal 5, @tenant.reload.voice_rotation_index
  end

  private

  ITALIAN = "+393331110001".freeze
  ENGLISH = "+14155550100".freeze

  def voice_for(number, contact: nil)
    call = @tenant.calls.create!(call_sid: SecureRandom.uuid, from_number: number, status: :screening, contact: contact)
    @tenant.next_rotated_voice!(call)
    call.reload.selected_voice
  end
end
