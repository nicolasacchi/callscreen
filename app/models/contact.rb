class Contact < ApplicationRecord
  include RotatingCursor

  belongs_to :tenant
  has_many :calls, dependent: :nullify

  has_many :contact_phrases, dependent: :destroy
  has_many :phrases,         through: :contact_phrases
  has_many :contact_tags,    dependent: :destroy
  has_many :tags,            through: :contact_tags

  validates :phone, presence: true,
                    uniqueness: { scope: :tenant_id }
  # Calls are matched on the E.164 number Telnyx sends, on every write path.
  before_validation { self.phone = PhoneNumberNormalizer.normalize(phone) if phone.present? }

  # Trusted or blocked, never both: CallPolicy checks the block first, so a
  # contact ticked "whitelisted" while still blocked kept being rejected, with
  # no push. The list that was just chosen wins; blocking wins a tie.
  before_validation :keep_one_list

  # The form's "Auto" option posts an empty string; store it as "no override".
  normalizes :language, with: ->(value) { value.presence }
  validates :language, inclusion: { in: %w[it en], allow_nil: true }

  scope :whitelisted, -> { where(whitelisted: true) }
  scope :blacklisted, -> { where(blacklisted: true) }

  def display_name
    name.presence || phone
  end

  def keep_one_list
    return unless whitelisted? && blacklisted?
    if will_save_change_to_whitelisted? && !will_save_change_to_blacklisted?
      self.blacklisted = false
    else
      self.whitelisted = false
    end
  end

  # Spam-classified calls from this contact within `within` (default 7 days).
  # Calls over the burst limit included: it only decides which voice they hear
  # (VoiceSelector). Verdicts about the caller: ClassifierFeedback.spam_verdicts.
  def recent_spam_count(within: 7.days)
    calls.where(created_at: within.ago.., status: :spam).count
  end
end
