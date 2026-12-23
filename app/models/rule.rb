class Rule < ApplicationRecord
  belongs_to :tenant

  # Defense in depth: modern Onigmo (Ruby >= 3.2) memoizes backtracking, so
  # classic ReDoS patterns no longer trip this timeout — it guards against
  # whatever pathological cases the memoizer doesn't cover.
  REGEX_VALIDATION_TIMEOUT = 0.05
  # A letter run and a digit run: patterns for phone numbers only backtrack on
  # the latter.
  REGEX_VALIDATION_INPUTS = [ ("a" * 100) + "X", "+" + ("3" * 100) + "X" ].freeze

  enum :rule_type, { prefix: 0, keyword: 1, regex: 2 }
  enum :action, { allow: 0, block: 1 }, prefix: :action

  validates :value, presence: true
  validates :rule_type, presence: true
  validates :action, presence: true
  validate :regex_value_is_safe
  # Existing rows of that kind must stay editable, if only to switch them off.
  validate :keyword_rules_only_block,
           if: -> { will_save_change_to_rule_type? || will_save_change_to_action? }

  before_validation :tidy_value

  scope :active, -> { where(active: true).order(priority: :desc) }

  # "+39 02" never equals the start of an E.164 number.
  def self.tidy_prefix(value)
    value.gsub(/[\s\-]/, "")
  end

  def matches_number?(phone_number)
    return false unless phone_number.present?

    case rule_type
    when "prefix"
      phone_number.start_with?(value)
    when "regex"
      phone_number.match?(Regexp.new(value, timeout: 1.0))
    else
      false
    end
  rescue RegexpError => e
    # A rule that cannot be evaluated does not match. Raising here would abort
    # call.initiated before the call is answered or rejected.
    Rails.logger.warn("Rule #{id}: regex failed at match time: #{e.class}: #{e.message}")
    false
  end

  def matches_transcript?(transcript)
    return false unless transcript.present? && keyword?
    transcript.downcase.include?(value.downcase)
  end

  private

  def regex_value_is_safe
    return unless rule_type == "regex" && value.present?

    re = Regexp.new(value, timeout: REGEX_VALIDATION_TIMEOUT)
    REGEX_VALIDATION_INPUTS.each { |input| re.match?(input) }
  rescue Regexp::TimeoutError
    # Before RegexpError: a timeout is one, and would be reported as "invalid".
    errors.add(:value, :regex_too_slow)
  rescue RegexpError => e
    errors.add(:value, :invalid_regex, reason: e.message)
  end

  # A keyword rule only ever acts by blocking (ScreeningJob); an "allow" one
  # would do nothing itself and hide a block rule ranked below it.
  def keyword_rules_only_block
    errors.add(:action, :keyword_must_block) if keyword? && action_allow?
  end

  def tidy_value
    return if value.blank?
    self.value = prefix? ? self.class.tidy_prefix(value) : value.strip
  end
end
