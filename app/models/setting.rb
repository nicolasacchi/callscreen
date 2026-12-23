class Setting < ApplicationRecord
  validates :key, presence: true, uniqueness: true

  DEFAULTS = {
    "greeting_text" => "Buongiorno. Questa chiamata potrebbe essere registrata. Chi parla e qual e' il motivo della chiamata?",
    "spam_sensitivity" => "0.5",
    "auto_delete_days" => "30",
    "auto_delete_transcripts_days" => "30",
    "telnyx_phone_number" => "+390999000001"
  }.freeze

  ALLOWED_VOICES = GreetingCatalog::ALLOWED_VOICES

  VALIDATORS = {
    "spam_sensitivity" => :validate_sensitivity,
    "auto_delete_days" => :validate_delete_days,
    "auto_delete_transcripts_days" => :validate_delete_days,
    "greeting_text" => :validate_text,
    "telnyx_phone_number" => :validate_phone_number
  }.freeze

  class InvalidValue < ArgumentError; end

  # How long call audio is kept (the auto_delete_days setting, 30 when unset).
  def self.recording_retention
    days = get("auto_delete_days").to_i
    (days.positive? ? days : 30).days
  end

  def self.get(key)
    find_by(key: key.to_s)&.value || DEFAULTS[key.to_s]
  end

  def self.valid_value?(key, value)
    validator = VALIDATORS[key.to_s]
    validator.nil? || send(validator, value)
  end

  def self.set(key, value)
    key_s = key.to_s
    raise InvalidValue, "Invalid value for #{key_s}" unless valid_value?(key_s, value)
    setting = find_or_initialize_by(key: key_s)
    setting.update!(value: value.to_s)
  end

  def self.all_with_defaults
    stored = all.index_by(&:key)
    DEFAULTS.map do |key, default|
      stored[key] || new(key: key, value: default, description: key.humanize)
    end
  end

  def self.validate_sensitivity(v)
    f = Float(v.to_s, exception: false)
    !f.nil? && f.between?(0.0, 1.0)
  end

  def self.validate_delete_days(v)
    i = Integer(v.to_s, exception: false)
    !i.nil? && i.between?(1, 3650)
  end

  def self.validate_phone_number(v)
    v.to_s.match?(Tenant::E164_FORMAT)
  end

  def self.validate_text(v)
    s = v.to_s
    s.length.between?(1, 500)
  end
end
