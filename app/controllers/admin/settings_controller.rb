module Admin
  # Global system settings (transcription engine, retention defaults, etc).
  # Per-tenant settings live on the Tenant model and are managed in
  # Admin::ProfileController. Only super-admins can change global settings.
  class SettingsController < BaseController
    before_action :require_super_admin!

    def show
      @settings = Setting.all_with_defaults
    end

    # All or nothing: one invalid value leaves every setting as it was.
    def update
      submitted = params.permit(settings: Setting::DEFAULTS.keys)[:settings].to_h
      @invalid_keys = submitted.keys.reject { |key| Setting.valid_value?(key, submitted[key]) }

      if @invalid_keys.empty?
        Setting.transaction { submitted.each { |key, value| Setting.set(key, value) } }
        redirect_to admin_settings_path, notice: t("admin.settings.saved")
      else
        @settings = Setting.all_with_defaults.each do |setting|
          setting.value = submitted[setting.key] if submitted.key?(setting.key)
        end
        render :show, status: :unprocessable_content
      end
    end
  end
end
