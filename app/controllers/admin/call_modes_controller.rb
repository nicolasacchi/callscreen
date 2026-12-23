module Admin
  # One-tap switches of the dashboard: what happens to callers for a while.
  class CallModesController < BaseController
    # The `for` keys each mode accepts; nil when it takes none.
    CHOICES = {
      "normal" => [ nil ],
      "open"   => %w[1h 4h morning],
      "quiet"  => %w[1h morning always]
    }.freeze

    def create
      mode = params[:mode]
      choice = params[:for].presence
      return head(:unprocessable_content) unless CHOICES[mode]&.include?(choice)

      tenant = viewing_tenant
      tenant.set_call_mode!(mode, end_time(tenant, mode, choice))
      AuditLog.record(action: "set_call_mode", subject: tenant, tenant: tenant, actor: current_tenant,
                      mode: mode, until: tenant.call_mode_until&.iso8601)
      redirect_to admin_root_path, notice: t("admin.call_modes.updated")
    end

    private

    def end_time(tenant, mode, choice)
      case choice
      when "1h" then 1.hour.from_now
      when "4h" then 4.hours.from_now
      when "morning" then tenant.next_local_hour(tenant.tod_morning_hour)
      else
        # Without an end the quiet hours would still win over "normal".
        tenant.next_local_hour(tenant.quiet_to_hour) if mode == "normal" && tenant.quiet_now?
      end
    end
  end
end
