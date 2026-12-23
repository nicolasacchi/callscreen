module Admin
  module CallPageHelper
    # In some countries the number does not tell the two apart.
    WHATSAPP_TYPES = %i[mobile fixed_or_mobile].freeze

    # nil for a landline: WhatsApp would only say that the number is not there.
    def whatsapp_url(number)
      return if number.blank?
      phone = Phonelib.parse(number, PhoneNumberNormalizer.default_country)
      "https://wa.me/#{phone.e164.delete_prefix("+")}" if phone.valid? && WHATSAPP_TYPES.include?(phone.type)
    end

    # [label key, text]. A screened call has the same words in both columns.
    def call_transcripts(call)
      [ [ "screening_transcript", call.screening_transcript ], [ "voicemail_transcript", call.voicemail_transcript ] ]
        .select { |_, text| text.present? }.uniq(&:last)
    end

    def call_audio?(call)
      (call.recording_local_path.present? || call.recording_url.present?) &&
        !call.recording_expired? && !call.recording_lost?
    end

    # What happens to the audio and the text if the owner does nothing; nil when
    # there is neither.
    def call_retention_sentence(call)
      return t("admin.calls.show.retention.kept") if call.kept_at

      dates = {
        "audio" => (CleanupRecordingsJob.deletion_date(call, "auto_delete_days") if call_audio?(call)),
        "text"  => (CleanupRecordingsJob.deletion_date(call, "auto_delete_transcripts_days") if call_transcripts(call).any?)
      }.compact.transform_values { |date| date.strftime("%d/%m/%Y") }
      return if dates.empty?
      return t("admin.calls.show.retention.#{dates.keys.join("_and_")}", date: dates.values.first) if dates.values.uniq.one?
      dates.map { |what, date| t("admin.calls.show.retention.#{what}", date: date) }.join(" ")
    end
  end
end
