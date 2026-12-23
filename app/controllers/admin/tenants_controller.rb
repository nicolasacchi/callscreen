module Admin
  # Super-admin CRUD over the multi-tenant directory. Sub-tenants must use
  # Admin::ProfileController to edit their own row.
  class TenantsController < BaseController
    before_action :require_super_admin!
    before_action :load_tenant, only: [ :show, :edit, :update, :destroy ]

    def index
      @tenants = Tenant.order(default_tenant: :desc, created_at: :asc)
    end

    def show
      @recent_calls = @tenant.calls.recent.includes(:contact).limit(20)
    end

    def new
      @tenant = Tenant.new
    end

    def create
      @tenant = Tenant.new(tenant_params)
      # Devise validates :password on create when present; require it here
      # so the operator must set an initial password for the new sub-tenant.
      if params[:tenant][:password].blank?
        @tenant.errors.add(:password, :required_for_new_tenant)
        render :new, status: :unprocessable_content
        return
      end

      if @tenant.save
        redirect_to admin_tenant_path(@tenant), notice: t("admin.tenants.created", name: @tenant.display_name)
      else
        render :new, status: :unprocessable_content
      end
    end

    def edit; end

    def update
      if @tenant.update(tenant_params)
        redirect_to admin_tenant_path(@tenant), notice: t("admin.tenants.updated")
      else
        render :edit, status: :unprocessable_content
      end
    end

    def destroy
      if @tenant.default?
        redirect_to admin_tenants_path, alert: t("admin.tenants.default_not_deletable")
        return
      end

      if @tenant.destroy
        # The deleted tenant may be the one being viewed.
        redirect_to admin_tenants_path(tenant_id: nil), notice: t("admin.tenants.deleted")
      else
        # restrict_with_error puts the message on errors[:base]
        reason = @tenant.errors.full_messages.first || t("admin.tenants.has_dependents")
        redirect_to admin_tenants_path, alert: t("admin.tenants.not_deleted", reason: reason)
      end
    end

    private

    def load_tenant
      @tenant = Tenant.find(params[:id])
    end

    def tenant_params
      permitted = [
        :name, :slug, :email, :mobile_number, :forward_back_number,
        :dedicated_number, :railsdav_username,
        :ntfy_url, :ntfy_priority,
        :greeting_variant, :greeting_voice, :greeting_tone, :greeting_language,
        :greeting_text,
        :spam_sensitivity, :max_recording_seconds, :screening_speech_timeout,
        :max_calls_per_caller_per_day, :auto_blacklist_threshold,
        :auto_blacklist_window_days,
        :spam_response_mode, :spam_troll_max_seconds,
        :auto_detect_language,
        :voice_clone_active, :voice_rotation_enabled,
        :admin, :active,
        { voice_rotation_voices: [] }
      ]
      permitted += [ :password, :password_confirmation ] if params[:tenant][:password].present?
      raw = params.require(:tenant).permit(*permitted)
      if raw.key?(:voice_rotation_voices)
        raw[:voice_rotation_voices] = Array(raw[:voice_rotation_voices]).reject(&:blank?).join(",")
      end
      raw
    end
  end
end
