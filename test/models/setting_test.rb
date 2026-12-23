require "test_helper"

class SettingTest < ActiveSupport::TestCase
  test "get returns persisted value when set" do
    Setting.set("greeting_text", "Pronto, chi parla?")
    assert_equal "Pronto, chi parla?", Setting.get("greeting_text")
  end

  test "get falls back to DEFAULTS when not persisted" do
    Setting.where(key: "spam_sensitivity").destroy_all
    assert_equal "0.5", Setting.get("spam_sensitivity")
  end

  test "set creates a new row and updates an existing one" do
    Setting.where(key: "auto_delete_days").destroy_all
    Setting.set("auto_delete_days", "60")
    assert_equal "60", Setting.find_by(key: "auto_delete_days").value
    Setting.set("auto_delete_days", "90")
    assert_equal "90", Setting.find_by(key: "auto_delete_days").value
  end

  test "all_with_defaults returns DEFAULTS overlaid with stored values" do
    Setting.where(key: "spam_sensitivity").destroy_all
    Setting.set("auto_delete_days", "45")

    list = Setting.all_with_defaults
    retention = list.find { |s| s.key == "auto_delete_days" }
    sensitivity = list.find { |s| s.key == "spam_sensitivity" }

    assert_equal "45", retention.value
    assert_equal "0.5", sensitivity.value
    assert_equal Setting::DEFAULTS.size, list.size
  end

  test "all_with_defaults leaves out rows stored for settings that no longer exist" do
    Setting.create!(key: "greeting_voice", value: "im_nicola")
    assert_not_includes Setting.all_with_defaults.map(&:key), "greeting_voice"
  end

  # === Validators (NEW M13) ===

  test "set accepts valid spam_sensitivity in 0..1" do
    assert_nothing_raised { Setting.set("spam_sensitivity", "0.0") }
    assert_nothing_raised { Setting.set("spam_sensitivity", "0.7") }
    assert_nothing_raised { Setting.set("spam_sensitivity", "1.0") }
  end

  test "set rejects spam_sensitivity outside 0..1 or non-numeric" do
    assert_raises(Setting::InvalidValue) { Setting.set("spam_sensitivity", "1.5") }
    assert_raises(Setting::InvalidValue) { Setting.set("spam_sensitivity", "-0.1") }
    assert_raises(Setting::InvalidValue) { Setting.set("spam_sensitivity", "abc") }
  end

  test "set rejects greeting_text longer than 500 chars" do
    assert_raises(Setting::InvalidValue) { Setting.set("greeting_text", "x" * 501) }
    assert_nothing_raised { Setting.set("greeting_text", "x" * 500) }
    assert_raises(Setting::InvalidValue) { Setting.set("greeting_text", "") }
  end

  test "auto_delete_days accepts 1..3650" do
    assert_nothing_raised { Setting.set("auto_delete_days", "30") }
    assert_nothing_raised { Setting.set("auto_delete_days", "365") }
    assert_raises(Setting::InvalidValue) { Setting.set("auto_delete_days", "0") }
    assert_raises(Setting::InvalidValue) { Setting.set("auto_delete_days", "10000") }
  end

  test "set ignores unknown keys (no validator, persists raw)" do
    assert_nothing_raised { Setting.set("custom_unknown_key", "anything goes") }
    assert_equal "anything goes", Setting.find_by(key: "custom_unknown_key").value
  end
end
