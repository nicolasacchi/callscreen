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

    def call_status_badge(status)
      tag.span(call_status_label(status), class: "badge badge-#{status}")
    end
  end
end
