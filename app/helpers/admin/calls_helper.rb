module Admin
  module CallsHelper
    ALLOWED_CLASSIFICATIONS = %w[spam legit uncertain].freeze

    def classification_badge_class(classification)
      key = ALLOWED_CLASSIFICATIONS.include?(classification.to_s) ? classification : "unknown"
      "badge-#{key}"
    end

    def classification_display(classification)
      key = ALLOWED_CLASSIFICATIONS.include?(classification.to_s) ? classification : "unknown"
      t("admin.call_status.#{key}")
    end

    def call_status_label(status)
      t("admin.call_status.#{status}")
    end

    # A call rejected for coming too often is stored as spam, but nobody said so.
    def call_status_badge(call)
      return tag.span(call_status_label(call.status), class: "badge badge-#{call.status}") unless RepeatedCalls.only_too_frequent?(call)
      # Withheld callers are not one insistent person.
      tag.span(t("admin.calls.#{call.listable_number? ? "too_frequent" : "too_many_withheld"}"), class: "badge badge-uncertain")
    end
  end
end
