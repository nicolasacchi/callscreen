module Admin
  module FollowUpHelper
    # Shown in the navigation and on the dashboard.
    def follow_up_count
      @follow_up_count ||= viewing_tenant.calls.follow_up_count
    end

    def follow_up_name(call) = CallPushText.new(call).caller_name

    def follow_up_time(call)
      local = call.created_at.in_time_zone(tenant_time_zone)
      days_ago = (Time.current.in_time_zone(tenant_time_zone).to_date - local.to_date).to_i
      return admin_time(call.created_at) if days_ago > 1
      t("follow_up.#{days_ago == 1 ? "yesterday" : "today"}", time: local.strftime("%H:%M"))
    end

    # Who a stranger might be, as the pushes say it: a claim, never an identity.
    def unverified_identity(call) = safe_join(CallPushText.new(call).identity_lines, tag.br).presence
  end
end
