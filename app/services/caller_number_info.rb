# What a number tells by itself: "Landline · Milan", "Mobile", "Abroad · France".
# The network operator is left out on purpose: numbers keep their prefix when
# they move to another one.
class CallerNumberInfo
  KINDS = %i[fixed_line mobile toll_free premium_rate shared_cost voip].freeze

  # nil when the number is not valid or says nothing useful.
  def self.describe(number, locale:)
    return if number.blank?
    phone = Phonelib.parse(number, PhoneNumberNormalizer.default_country)
    return unless phone.valid?

    text = ->(key) { I18n.t(key, scope: "pushes.number", locale: locale) }
    unless phone.country == PhoneNumberNormalizer.default_country
      # Satellite and international freephone ranges belong to no country.
      country = I18n.t(:countries, locale: locale)[phone.country.to_sym]
      return [ text.call(:abroad), country ].compact.join(" · ")
    end

    kind = text.call(phone.type) if KINDS.include?(phone.type)
    # phonelib knows the places by their English names only.
    place = phone.geo_name
    place = text.call(:places)[place.to_sym] || place if place
    [ kind, place ].compact.join(" · ").presence
  end
end
