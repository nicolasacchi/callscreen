# Resolves "it" or "en" for a call: the language it is greeted in, and what
# Whisper is told to expect unless the number is foreign.
#
# Precedence:
#   1. contact.language override (if the contact exists and set the field)
#   2. tenant.auto_detect_language ? language_from_e164 : tenant.greeting_language[0..1]
class LanguageResolver
  ALLOWED = %w[it en].freeze

  def self.for(call)
    return "it" if call.nil?

    contact = call.contact
    if contact && ALLOWED.include?(contact.language.to_s)
      return contact.language
    end

    tenant = call.tenant
    # A withheld number says nothing about the caller's country: guessing
    # "not +39, so English" greeted Italian callers in English.
    if tenant&.auto_detect_language && call.from_number.to_s.start_with?("+")
      from_e164(call.from_number)
    else
      pinned = tenant&.greeting_language.to_s[0, 2].to_s.downcase
      ALLOWED.include?(pinned) ? pinned : "it"
    end
  end

  def self.from_e164(number)
    number.to_s.start_with?("+39") ? "it" : "en"
  end

  # Known and not Italian. A withheld number is neither.
  def self.foreign_number?(call)
    number = call.from_number.to_s
    number.start_with?("+") && !number.start_with?("+39")
  end
end
