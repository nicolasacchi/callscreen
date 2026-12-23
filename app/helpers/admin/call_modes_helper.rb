module Admin
  module CallModesHelper
    # One sentence: until when, and what happens to callers.
    def call_mode_sentence(tenant, at:)
      t("admin.call_modes.now.#{tenant.current_call_mode(at: at)}",
        until: call_mode_until_text(tenant.current_call_mode_ends_at(at: at), at: at))
    end

    private

    # Every choice ends within a day, so the end is either today or tomorrow.
    def call_mode_until_text(ends_at, at:)
      return t("admin.call_modes.until.changed") unless ends_at
      local = ends_at.in_time_zone(tenant_time_zone)
      day = local.to_date == at.in_time_zone(tenant_time_zone).to_date ? "today" : "tomorrow"
      t("admin.call_modes.until.#{day}", time: local.strftime("%H:%M"))
    end
  end
end
