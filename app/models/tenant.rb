require "ipaddr"

class Tenant < ApplicationRecord
  include RotatingCursor

  self.table_name = "tenants"

  devise :database_authenticatable, :rememberable, :validatable,
         :lockable, :timeoutable, :trackable

  has_many :calls,    dependent: :restrict_with_error
  has_many :contacts, dependent: :restrict_with_error
  has_many :rules,    dependent: :restrict_with_error
  has_many :audit_logs, dependent: :nullify
  has_many :acted_audit_logs, class_name: "AuditLog", foreign_key: :actor_id, dependent: :nullify

  has_many :phrases, dependent: :destroy   # tenant-owned phrases
  has_many :tags,    dependent: :destroy
  has_many :tenant_phrases, dependent: :destroy
  has_many :default_pool_phrases, through: :tenant_phrases, source: :phrase

  ALLOWED_VOICES    = GreetingCatalog::ALLOWED_VOICES
  SPAM_RESPONSE_MODES = %w[silent polite_disclose time_waster].freeze
  USERNAME_FORMAT   = /\A[a-z0-9._-]+\z/i
  E164_FORMAT       = /\A\+?[0-9]{6,15}\z/
  SLUG_FORMAT       = /\A[a-z0-9._-]+\z/
  SIP_SCHEME        = /\Asips?:/i
  # user@domain with an optional port: no password and no parameters.
  SIP_FORMAT        = /\Asips?:[a-z0-9._+-]{1,64}@(?:[a-z0-9-]{1,63}\.){1,10}[a-z0-9-]{1,63}(?::[0-9]{1,5})?\z/i
  # The part before the @ is a phone number: only digits and separators, five digits or more.
  SIP_NUMBER_USER   = /\Asips?:(?:[+._-]*[0-9]){5,}[+._-]*@/i
  CALL_MODES        = %w[normal open quiet].freeze

  validates :slug,
            presence: true,
            uniqueness: { case_sensitive: false },
            format: { with: SLUG_FORMAT }

  validates :mobile_number,
            uniqueness: { allow_nil: true },
            format: { with: E164_FORMAT, allow_nil: true }

  validates :dedicated_number,
            uniqueness: { allow_nil: true },
            format: { with: E164_FORMAT, allow_nil: true }

  validates :forward_back_number,
            format: { with: Regexp.union(E164_FORMAT, SIP_FORMAT), allow_blank: true }
  # Allowed callers are transferred here on the operator's Telnyx account, so a
  # tenant must not be able to point it at a premium or far-away number, nor
  # hide one in a SIP address, which has no prefix to check.
  validate :forward_back_sip_user_is_a_name
  # Checked only when the number changes: existing rows keep saving.
  # The tenant's own mobile (set by an administrator) is always acceptable.
  validate :forward_back_number_in_allowed_prefixes,
           if: -> { will_save_change_to_forward_back_number? && forward_back_number != mobile_number }
  # Spoken through TTS and Telnyx `speak`; the global settings carry the same cap.
  validates :greeting_text, length: { maximum: 500 }, if: :will_save_change_to_greeting_text?

  validates :railsdav_username,
            format: { with: USERNAME_FORMAT, allow_blank: true }

  validates :greeting_voice,    inclusion: { in: ALLOWED_VOICES }, allow_blank: true
  validates :greeting_language, format: { with: /\A[a-z]{2}-[A-Z]{2}\z/, allow_blank: true }
  validate  :voice_rotation_voices_known, if: :will_save_change_to_voice_rotation_voices?
  validate  :greeting_variant_in_catalog
  validate  :greeting_tone_in_catalog

  validates :spam_sensitivity,
            numericality: { greater_than_or_equal_to: 0.0, less_than_or_equal_to: 1.0, allow_nil: true }
  validates :max_recording_seconds,
            numericality: { only_integer: true, greater_than_or_equal_to: 5, less_than_or_equal_to: 600, allow_nil: true }
  validates :max_calls_per_caller_per_day,
            numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 1000, allow_nil: true }
  validates :auto_blacklist_threshold,
            numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 100, allow_nil: true }
  validates :auto_blacklist_window_days,
            numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 365, allow_nil: true }

  validates :call_mode, inclusion: { in: CALL_MODES }
  validates :quiet_from_hour, :quiet_to_hour, :follow_up_hour,
            numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 23, allow_nil: true }
  validate :quiet_hours_complete

  validates :admin_locale, inclusion: { in: %w[it en] }
  validates :spam_response_mode, inclusion: { in: SPAM_RESPONSE_MODES }
  validates :spam_troll_max_seconds,
            numericality: { only_integer: true, greater_than_or_equal_to: 30, less_than_or_equal_to: 300 }

  validate :screening_speech_timeout_valid
  validate :only_one_default_tenant
  validate :voice_clone_active_requires_consent_and_sample
  validate :tod_hours_in_range_and_monotonic
  validate :time_zone_is_resolvable
  # Only when it changes: a row saved under an older rule, or a name that has
  # come to resolve elsewhere, must not block saving another field.
  validate :ntfy_url_safe, if: :will_save_change_to_ntfy_url?
  validate :changed_numbers_have_country_code

  # A phrase is rendered once per voice; a tenant who picks another voice needs
  # their own phrases rendered for it, or callers get the robotic fallback.
  after_commit :render_phrases_for_new_voices, on: :update, if: :voice_added?

  before_validation :nilify_blank_numbers
  before_validation :normalize_numbers
  before_validation :normalize_ntfy_url
  before_validation :default_forward_back_to_mobile, on: :create

  scope :active, -> { where(active: true) }

  def self.default
    find_by(default_tenant: true)
  end

  def default?
    default_tenant
  end

  def super_admin?
    admin
  end

  # Devise hook: a deactivated tenant (active=false) cannot authenticate. The
  # super-admin "Active" toggle was previously cosmetic — unticking it left the
  # tenant with full login + access to their own caller PII (a GDPR exposure).
  # `super` chains the lockable/timeoutable checks so those still apply. The
  # column is NOT NULL default true, so existing tenants are unaffected.
  def active_for_authentication?
    super && active?
  end

  def inactive_message
    active? ? super : :inactive
  end

  def display_name
    name.presence || slug.presence || email
  end

  # Per-tenant cloned voice lives in storage/greetings/<slug>/_t<id>/<tone>.wav.
  # The "_t" prefix can never collide with a Kokoro voice slug (Kokoro
  # voices match [a-z]{2}_[a-z]+) so the path is unambiguous.
  def cloned_voice_dir
    "_t#{id}"
  end

  def voice_clone_ready?
    voice_clone_active? && voice_clone_rendered_at.present?
  end

  def voice_rotation_voice_list
    split_voices(voice_rotation_voices)
  end

  def voice_rotation_ready?
    voice_rotation_enabled? && voice_rotation_voice_list.any?
  end

  # Gives the call the next voice of the rotation and moves the cursor by one.
  # Only voices native to the caller's language take turns, if the list has any.
  #
  # The cursor counts calls in every language, so alone it would repeat a voice
  # when languages alternate: the turn goes to the voice that callers of this
  # language heard longest ago, and the cursor decides among those they have not
  # heard.
  def next_rotated_voice!(call)
    list = voice_rotation_voice_list
    return if list.empty?

    language = LanguageResolver.for(call)
    voices = list.select { |voice| GreetingCatalog.native_voice?(voice, language) }.presence || list
    # The call is written under the lock too: the next one looks at it.
    with_lock do
      heard = voices_heard_lately(voices, language)
      voice = voices.rotate(voice_rotation_index).max_by { |candidate| heard.index(candidate) || heard.size }
      update_column(:voice_rotation_index, (voice_rotation_index + 1) % (list.size * 1_000))
      call.update_columns(selected_voice: voice)
      voice
    end
  end

  # What happens to callers now. A mode chosen by hand wins until it ends;
  # "normal" with an end is how the owner lifts the quiet hours for one night.
  def current_call_mode(at: Time.current)
    return call_mode if manual_call_mode?(at)
    quiet_now?(at: at) ? "quiet" : "normal"
  end

  # nil when the current mode lasts until somebody changes it.
  def current_call_mode_ends_at(at: Time.current)
    return call_mode_until if manual_call_mode?(at)
    return unless quiet_hours?
    next_local_hour(quiet_now?(at: at) ? quiet_to_hour : quiet_from_hour, after: at)
  end

  def set_call_mode!(mode, until_time)
    raise ArgumentError, "unknown call mode: #{mode.inspect}" unless CALL_MODES.include?(mode)
    assign_attributes(call_mode: mode, call_mode_until: until_time)
    # An unrelated outdated field must not keep the owner from silencing the phone.
    save!(validate: false)
  end

  # Both hours equal means no quiet hours.
  def quiet_hours?
    quiet_from_hour.present? && quiet_to_hour.present? && quiet_from_hour != quiet_to_hour
  end

  # Inside the daily quiet hours, whatever mode was chosen by hand.
  def quiet_now?(at: Time.current)
    return false unless quiet_hours?
    hour = at.in_time_zone(local_zone).hour
    if quiet_from_hour < quiet_to_hour
      hour >= quiet_from_hour && hour < quiet_to_hour
    else
      hour >= quiet_from_hour || hour < quiet_to_hour
    end
  end

  # What the owner's clock shows.
  def local_time(at = Time.current) = at.in_time_zone(local_zone)

  # The next time the owner's clock strikes this hour.
  def next_local_hour(hour, after: Time.current)
    local = after.in_time_zone(local_zone)
    today = local.change(hour: hour)
    today > local ? today : (local + 1.day).change(hour: hour)
  end

  # E.164, or nil when the value cannot be read safely. More than ten digits
  # with neither "+"/"00" nor Italy's 39 are likely a foreign number missing its
  # "+": 33612345678 (France) also parses as an Italian mobile.
  def self.normalize_number(value)
    value = value.to_s.strip
    return if value.match?(SIP_SCHEME)
    digits = value.delete("^0-9")
    return unless value.start_with?("+", "00") || digits.length <= 10 || digits.start_with?("39")
    PhoneNumberNormalizer.e164(value)
  end

  private

  def manual_call_mode?(at)
    call_mode_until ? at < call_mode_until : call_mode != "normal"
  end

  def local_zone
    Time.find_zone(time_zone) || Time.find_zone!("Europe/Rome")
  end

  def quiet_hours_complete
    return if quiet_from_hour.nil? == quiet_to_hour.nil?
    errors.add(:base, :quiet_hours_incomplete)
  end

  # Newest first.
  def voices_heard_lately(voices, language)
    calls.where(selected_voice: voices).includes(:contact).order(id: :desc).limit(50)
         .select { |call| LanguageResolver.for(call) == language }
         .map(&:selected_voice)
  end

  def split_voices(list)
    list.to_s.split(",").map(&:strip).reject(&:empty?)
  end

  # voice_rotation_voices is a free-text comma-separated column edited from
  # the profile/tenant forms. Every entry must be a known Kokoro/Chatterbox
  # voice or this tenant's own cloned-voice dir (_t<own id>). This blocks a
  # tenant from injecting a path-traversal component (e.g. "../../etc") that
  # would flow into GreetingsStorage.path_for, and from referencing another
  # tenant's cloned voice (_t<other id>).
  CLONED_VOICE_FORMAT = /\A_t\d+\z/

  def self.forward_number_prefixes
    (ENV["FORWARD_NUMBER_PREFIXES"].presence || "+39").split(",").map(&:strip).reject(&:empty?)
  end

  def forward_back_sip_user_is_a_name
    return unless forward_back_number&.match?(SIP_FORMAT) && forward_back_number.match?(SIP_NUMBER_USER)
    errors.add(:forward_back_number, :sip_user_is_number)
  end

  def forward_back_number_in_allowed_prefixes
    return if forward_back_number.blank? || forward_back_number.match?(SIP_SCHEME)
    prefixes = self.class.forward_number_prefixes
    return if prefixes.any? { |prefix| forward_back_number.start_with?(prefix) }
    errors.add(:forward_back_number, :prefix_not_allowed,
               prefixes: prefixes.join(I18n.t("activerecord.errors.or_connector")))
  end

  def voice_rotation_voices_known
    return if voice_rotation_voices.blank?
    # The clone counts as this tenant's voice only once they consented to it.
    own_clone = cloned_voice_dir if persisted? && voice_clone_consent_at.present?
    bad = voice_rotation_voice_list.reject do |v|
      ALLOWED_VOICES.include?(v) || (v.match?(CLONED_VOICE_FORMAT) && v == own_clone)
    end
    return if bad.empty?
    errors.add(:voice_rotation_voices, :unknown_voices, voices: bad.join(", "))
  end

  def voice_clone_active_requires_consent_and_sample
    return unless voice_clone_active?
    if voice_clone_consent_at.blank?
      errors.add(:voice_clone_active, :consent_required)
    end
    if voice_sample_path.blank?
      errors.add(:voice_clone_active, :sample_required)
    end
  end

  # Blank → nil so the partial unique indexes (mobile_number / dedicated_number
  # IS NOT NULL) let multiple unset tenants coexist instead of colliding on "".
  def nilify_blank_numbers
    self.mobile_number    = nil if mobile_number.blank?
    self.dedicated_number = nil if dedicated_number.blank?
  end

  NUMBER_COLUMNS = %i[mobile_number dedicated_number forward_back_number].freeze
  STRICT_E164 = /\A\+[1-9][0-9]{5,14}\z/

  # Routing compares these with the E.164 numbers Telnyx sends: "3331234567" or
  # "393331234567" would save and then never match a call. Only for a number
  # being set now: rewriting an old one would subject it to the checks below on
  # an unrelated save (`rake callscreen:normalize_numbers` repairs those).
  def normalize_numbers
    NUMBER_COLUMNS.each do |column|
      next unless will_save_change_to_attribute?(column)
      value = self[column]
      next if value.blank?
      # Phone keyboards write "Sip:" at the start of a field.
      self[column] = self.class.normalize_number(value) || value.strip.sub(SIP_SCHEME, &:downcase)
    end
  end

  # Only for a number being set now, so a row saved under the older, looser
  # rule can still be edited.
  def changed_numbers_have_country_code
    NUMBER_COLUMNS.each do |column|
      next unless will_save_change_to_attribute?(column)
      value = self[column]
      next if value.blank? || value.match?(STRICT_E164) || value.match?(SIP_SCHEME) || errors[column].any?
      errors.add(column, :country_code_required)
    end
  end

  def voice_added?
    return true if saved_change_to_greeting_voice?
    before, after = saved_change_to_voice_rotation_voices
    (split_voices(after) - split_voices(before)).any?
  end

  # Shared phrases are rendered for the voices in use, so a voice nobody had
  # picked before may have no audio for them.
  def render_phrases_for_new_voices
    phrases.find_each { |phrase| PhraseRenderJob.perform_later(phrase.id) }

    voices = [ greeting_voice, *voice_rotation_voice_list ].compact_blank
               .flat_map { |voice| %w[it en].map { |lang| GreetingCatalog.voice_for_language(voice, lang) } }
               .uniq & GreetingCatalog::VOICE_SLUGS
    Phrase.where(tenant_id: nil).find_each do |phrase|
      next if voices.all? { |voice| GreetingsStorage.path_for(phrase.slug, voice, "natural").exist? }
      PhraseRenderJob.perform_later(phrase.id)
    end
  end

  def default_forward_back_to_mobile
    return unless forward_back_number.blank?
    return unless mobile_number.present? && mobile_number.match?(E164_FORMAT)
    self.forward_back_number = mobile_number
  end

  def greeting_variant_in_catalog
    return if greeting_variant.blank?
    # Accept any phrase visible to this tenant (shared system rows + own).
    visible = Phrase.where(slug: greeting_variant.to_s)
                    .where("tenant_id IS NULL OR tenant_id = ?", id)
    return if visible.exists?
    errors.add(:greeting_variant, :unknown_phrase)
  end

  def greeting_tone_in_catalog
    return if greeting_tone.blank?
    return if GreetingCatalog::TONE_SLUGS.include?(greeting_tone.to_s)
    errors.add(:greeting_tone, :unknown_tone, tones: GreetingCatalog::TONE_SLUGS.join(", "))
  end

  def screening_speech_timeout_valid
    s = screening_speech_timeout.to_s
    return if s.blank? || s == "auto"
    i = Integer(s, exception: false)
    return if i&.between?(1, 60)
    errors.add(:screening_speech_timeout, :invalid)
  end

  def only_one_default_tenant
    return unless default_tenant?
    other = self.class.where(default_tenant: true).where.not(id: id)
    errors.add(:default_tenant, :already_taken) if other.exists?
  end

  def time_zone_is_resolvable
    return if time_zone.blank?
    return if Time.find_zone(time_zone)
    errors.add(:time_zone, :unknown_time_zone)
  end

  # Trim surrounding whitespace and supply a default scheme BEFORE validation so
  # the stored value is exactly what was validated and what NotifyJob will POST
  # to. A copy-pasted URL with a trailing newline/space (or a bare hostname like
  # "ntfy.example.com/topic") otherwise validated clean on a stripped copy yet
  # made every HTTParty.post raise URI::InvalidURIError — swallowed as a silent
  # lost push, with the profile looking fine.
  def normalize_ntfy_url
    return unless ntfy_url.is_a?(String) && will_save_change_to_ntfy_url?
    v = ntfy_url.strip
    # Prepend https:// only for a truly scheme-less value (bare hostname). A
    # value that already carries a scheme (even a disallowed one like ftp://) is
    # left as-is so ntfy_url_safe can reject it rather than mask it.
    if v.present? && v != "disabled" && v !~ %r{\A[a-z][a-z0-9+.\-]*://}i
      v = "https://#{v}"
    end
    self.ntfy_url = v
  end

  # ntfy_url is tenant-controlled (set from the profile form) and the NotifyJob
  # worker POSTs to it server-side — a blind SSRF / internal-probe vector if
  # left unchecked. Allow blank (ENV fallback) and the "disabled" sentinel.
  # Otherwise require an http(s) URL whose host is not an IP literal in a
  # private / loopback / link-local range (the cloud-metadata + internal-service
  # probe vectors). A bare hostname is accepted — normalize_ntfy_url prepends
  # https:// — so operators can point at self-hosted ntfy on public domains.
  def ntfy_url_safe
    raw = ntfy_url.to_s.strip
    return if raw.blank? || raw == "disabled"

    uri = begin
      URI.parse(raw)
    rescue URI::InvalidURIError
      nil
    end
    unless uri.is_a?(URI::HTTP) && uri.host.present?
      errors.add(:ntfy_url, :invalid)
      return
    end
    return if SsrfGuard.trusted?(uri.hostname)
    # NtfyNotifier checks again right before each POST: what a name resolves to
    # can change after it was saved.
    errors.add(:ntfy_url, :not_public) if SsrfGuard.internal?(uri.hostname)
  end

  def tod_hours_in_range_and_monotonic
    hours = [ tod_morning_hour, tod_afternoon_hour, tod_evening_hour, tod_night_hour ]
    return if hours.all?(&:nil?)
    unless hours.all? { |h| h.is_a?(Integer) && (0..23).cover?(h) }
      errors.add(:base, :tod_hours_out_of_range)
      return
    end
    sorted = hours.sort
    if sorted != hours
      errors.add(:base, :tod_hours_out_of_order)
    end
    if sorted.uniq.size != sorted.size
      errors.add(:base, :tod_hours_not_distinct)
    end
  end
end
