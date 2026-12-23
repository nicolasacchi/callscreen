module Admin
  class BaseController < ApplicationController
    before_action :authenticate_tenant!
    before_action :set_current_tenant
    around_action :switch_locale
    layout "admin"

    helper_method :current_tenant, :super_admin?, :viewing_tenant

    # Pages that show and save only the signed-in tenant's own data. A tenant_id
    # carried over from another page would put "you are viewing X" above a form
    # that saves the super-admin's own settings.
    def self.own_tenant_only!
      self.own_tenant_only = true
      before_action :drop_tenant_id
    end
    class_attribute :own_tenant_only, default: false, instance_writer: false

    private

    def drop_tenant_id
      redirect_to url_for(only_path: true) if request.get? && params[:tenant_id].present?
    end

    # Render the admin console in the tenant's chosen language (P2-4). Falls
    # back to the app default (:it) when unset or invalid.
    def switch_locale(&action)
      locale = current_tenant&.admin_locale
      locale = I18n.default_locale unless I18n.available_locales.map(&:to_s).include?(locale.to_s)
      I18n.with_locale(locale, &action)
    end

    # The currently logged-in Tenant (Devise resource).
    def current_tenant
      @current_tenant ||= warden.user(:tenant)
    end

    def set_current_tenant
      Current.tenant = current_tenant
    end

    def super_admin?
      current_tenant&.super_admin?
    end

    # Most admin pages operate on the current tenant's data only. Super-admins
    # may "view" another tenant by passing ?tenant_id=… on cross-tenant pages.
    # Per-resource controllers should call `viewing_tenant` to get the active
    # tenant scope, falling back to current_tenant for non-super-admins.
    def viewing_tenant
      @viewing_tenant ||= if super_admin? && params[:tenant_id].present? && !own_tenant_only
        Tenant.find(params[:tenant_id]).tap { |tenant| audit_impersonation_once(tenant) }
      else
        current_tenant
      end
    end

    # While a super-admin views another tenant, every link and redirect of the
    # console keeps pointing at that tenant's records; without it the row links
    # of a cross-tenant list look the id up among the admin's own and 404.
    def default_url_options
      return super if own_tenant_only || params[:tenant_id].blank? || !super_admin?
      super.merge(tenant_id: params[:tenant_id])
    end

    # Super-admin cross-tenant *mutations* already write their own AuditLog
    # entries with actor:; reads didn't. Log one entry per session per
    # impersonated tenant so the read side of impersonation is visible in the
    # audit trail without spamming it on every page load.
    def audit_impersonation_once(tenant)
      return if tenant.id == current_tenant.id
      audited = session[:impersonation_audited_tenant_ids] ||= []
      return if audited.include?(tenant.id)
      AuditLog.record(action: "impersonate_tenant", subject: tenant,
                      tenant: tenant, actor: current_tenant, source: "admin")
      audited << tenant.id
    end

    def require_super_admin!
      head :forbidden unless super_admin?
    end

    def paginate(scope, per: 25)
      page = [ params[:page].to_i, 1 ].max
      total = scope.count
      offset = (page - 1) * per
      records = scope.offset(offset).limit(per)
      @pagination = {
        current_page: page,
        per_page: per,
        total_count: total,
        total_pages: (total.to_f / per).ceil
      }
      records
    end
  end
end
