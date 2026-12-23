class Phrase < ApplicationRecord
  # Reserved slugs from the seeded shared catalog — user-authored phrases
  # cannot use these. Source of truth for the seed in
  # db/migrate/20260505000003_populate_system_phrases.rb.
  RESERVED_SYSTEM_SLUGS = %w[
    formal_lei informal_tu business_meeting brief_lei brief_tu
    apologetic direct warm delegate_voicemail bilingual_short
    clarify voicemail_prompt goodbye_spam goodbye_short no_answer
    spam_disclose
    troll_intro troll_hold_loop troll_voice_menu troll_apology troll_disclose
  ].freeze

  KINDS = %w[
    user
    system_clarify system_voicemail_prompt
    system_goodbye_spam system_goodbye_short system_no_answer
    system_spam_disclose
    system_troll_intro system_troll_hold_loop system_troll_voice_menu
    system_troll_apology system_troll_disclose
  ].freeze

  RENDER_STATUSES = %w[pending rendering rendered failed].freeze
  TIMES_OF_DAY    = %w[any morning afternoon evening night].freeze
  DAYS_OF_WEEK    = %w[any weekday weekend monday tuesday wednesday thursday friday saturday sunday].freeze

  SLUG_FORMAT     = /\A[a-z0-9_]{1,40}\z/

  belongs_to :tenant, optional: true                # nil for shared/system

  has_many :phrase_tags,    dependent: :destroy
  has_many :tags,           through: :phrase_tags
  has_many :contact_phrases, dependent: :destroy
  has_many :contacts,       through: :contact_phrases
  has_many :tenant_phrases, dependent: :destroy
  has_many :tenants_via_default_pool, through: :tenant_phrases, source: :tenant

  validates :slug, presence: true, format: { with: SLUG_FORMAT }
  validates :slug, uniqueness: { scope: :tenant_id }
  validates :label, presence: true
  # Tenant-written text goes to TTS once per voice and tone, on the one thread
  # that renders audio. System texts come from the catalog and are not capped.
  validates :text_it, :text_en, length: { maximum: 1000 },
                                if: -> { kind == "user" && (will_save_change_to_text_it? || will_save_change_to_text_en?) }
  validates :kind, inclusion: { in: KINDS }
  validates :render_status, inclusion: { in: RENDER_STATUSES }
  validates :time_of_day, inclusion: { in: TIMES_OF_DAY }
  validates :day_of_week, inclusion: { in: DAYS_OF_WEEK }
  validate  :at_least_one_language
  validate  :reserved_slug_only_for_system_rows
  # Rendered audio is stored by slug alone (greetings/<slug>/<voice>/<tone>.wav),
  # so two tenants sharing a slug would overwrite each other's recordings.
  # Checked only when the slug is new or changes, so existing rows keep saving.
  validate  :slug_free_across_tenants, if: -> { tenant_id.present? && (new_record? || will_save_change_to_slug?) }
  validate  :forbid_system_kind_change_on_persisted

  before_save :reset_render_on_text_change

  def slug_free_across_tenants
    return if errors[:slug].any? # already told why (taken, malformed, reserved)

    taken = self.class.where(slug: slug).where.not(id: id)
                .where("tenant_id IS NULL OR tenant_id <> ?", tenant_id).exists?
    errors.add(:slug, :used_by_another_phrase) if taken
  end
  after_commit :enqueue_render_if_text_changed, on: [ :create, :update ]
  after_destroy_commit :schedule_wav_cleanup

  scope :rendered, -> { where(render_status: "rendered") }
  scope :pending,  -> { where(render_status: "pending") }

  scope :with_text, ->(lang) {
    raise ArgumentError, "lang must be 'it' or 'en'" unless %w[it en].include?(lang.to_s)
    lang.to_s == "it" ? where.not(text_it: [ nil, "" ]) : where.not(text_en: [ nil, "" ])
  }

  # Matches phrases whose day_of_week is compatible with the given Date
  # or DayOfWeekSlot symbol. A phrase is compatible if its day_of_week
  # is `any`, the specific day symbol, or the matching weekday/weekend
  # bucket.
  scope :matching_day, ->(day_or_date) {
    eligible = DayOfWeekSlot.eligible_values(day_or_date)
    where(day_of_week: eligible)
  }

  # Phrases visible to a given tenant: shared + own. Column qualified
  # with the table name so the scope composes safely with joins onto
  # tables that also have a `tenant_id` column (tenant_phrases, etc.).
  scope :visible_to, ->(tenant) {
    return where(phrases: { tenant_id: nil }) unless tenant
    where("phrases.tenant_id IS NULL OR phrases.tenant_id = ?", tenant.id)
  }

  # Returns the text in the requested language, falling back to the
  # other language if missing. Mirrors the old GreetingCatalog::Variant#text.
  def text(lang)
    lang = lang.to_s
    case lang
    when "it" then text_it.presence || text_en.presence
    when "en" then text_en.presence || text_it.presence
    else
      text_it.presence || text_en.presence
    end
  end

  def system?
    kind != "user"
  end

  private

  def at_least_one_language
    return if text_it.present? || text_en.present?
    errors.add(:base, :text_missing)
  end

  def reserved_slug_only_for_system_rows
    return if tenant_id.nil?  # shared rows authored by the seed are exempt
    return unless RESERVED_SYSTEM_SLUGS.include?(slug)
    errors.add(:slug, :reserved_slug)
  end

  def forbid_system_kind_change_on_persisted
    return unless persisted? && kind_changed?
    return if kind_was == "user"  # user → user changes are fine
    errors.add(:kind, :system_kind_fixed)
  end

  def reset_render_on_text_change
    return unless persisted?
    return unless text_it_changed? || text_en_changed?
    self.render_status     = "pending"
    self.last_render_error = nil
  end

  def enqueue_render_if_text_changed
    # On create: always enqueue. On update: only when text changed.
    return unless previously_new_record? || saved_change_to_text_it? || saved_change_to_text_en?
    remove_cloned_audio
    enqueue_render!
  end

  # The cloned voice is rendered only from the voice-sample page, so its file
  # would go on saying the old text (or that of a deleted phrase with the same
  # slug). Without it callers hear the tenant's normal voice.
  def remove_cloned_audio
    return if tenant.nil?
    FileUtils.rm_rf(GreetingsStorage.path_for(slug, tenant.cloned_voice_dir, "natural").dirname)
  end

  def enqueue_render!
    PhraseRenderJob.perform_later(id)
  rescue StandardError => e
    Rails.logger.warn("Phrase##{id} enqueue_render! failed: #{e.class}: #{e.message}")
  end

  def schedule_wav_cleanup
    PhraseCleanupJob.set(wait: 10.minutes).perform_later(slug)
  rescue StandardError => e
    Rails.logger.warn("Phrase##{id} schedule_wav_cleanup failed: #{e.class}: #{e.message}")
  end
end
