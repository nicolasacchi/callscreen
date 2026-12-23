module Admin
  # Each Tenant edits their OWN per-tenant settings here: greeting choice,
  # spam sensitivity, dial-back number, ntfy URL, abuse limits, etc.
  # No tenant_id parameter — always operates on `current_tenant`.
  class ProfilesController < BaseController
    own_tenant_only!

    def show
      @tenant = current_tenant
    end

    def edit
      @tenant = current_tenant
    end

    def update
      @tenant = current_tenant
      assign_default_pool(@tenant)
      if @tenant.update(profile_params)
        redirect_to admin_profile_path, notice: t("admin.profiles.updated")
      else
        render :edit, status: :unprocessable_content
      end
    end

    private

    def profile_params
      raw = params.require(:tenant).permit(
        :name,
        :forward_back_number,
        :ntfy_url,
        :ntfy_priority,
        :greeting_variant,
        :greeting_voice,
        :greeting_tone,
        :greeting_language,
        :greeting_text,
        :spam_sensitivity,
        :max_recording_seconds,
        :screening_speech_timeout,
        :max_calls_per_caller_per_day,
        :auto_blacklist_threshold,
        :auto_blacklist_window_days,
        :auto_report_spam_globally,
        :auto_detect_language,
        :admin_locale,
        :time_zone,
        :tod_morning_hour,
        :tod_afternoon_hour,
        :tod_evening_hour,
        :tod_night_hour,
        :quiet_from_hour,
        :quiet_to_hour,
        :follow_up_hour,
        :voice_clone_active,
        :voice_rotation_enabled,
        voice_rotation_voices: []
      )
      # mobile_number decides which tenant a forwarded call belongs to: a tenant
      # who could set it could claim someone else's calls. Admins only.
      raw[:mobile_number] = params[:tenant][:mobile_number] if current_tenant.super_admin? && params[:tenant].key?(:mobile_number)

      # Multi-checkbox → comma-separated string (DB column is :string, not array)
      if raw.key?(:voice_rotation_voices)
        new_list = Array(raw[:voice_rotation_voices]).reject(&:blank?).join(",")
        # Reset the rotation counter whenever the list changes so the
        # cycle restarts cleanly from the first voice.
        if new_list != current_tenant.voice_rotation_voices.to_s
          raw[:voice_rotation_index] = 0
        end
        raw[:voice_rotation_voices] = new_list
      end

      raw
    end

    def assign_default_pool(tenant)
      return unless params.dig(:tenant, :default_pool_phrase_ids)
      ids = Array(params[:tenant][:default_pool_phrase_ids]).map(&:to_i).reject(&:zero?)
      visible = Phrase.visible_to(tenant).where(id: ids).pluck(:id)

      # Sync tenant_phrases: drop removed, add new, preserve position by
      # the order the user ticked them.
      ActiveRecord::Base.transaction do
        tenant.tenant_phrases.where.not(phrase_id: visible).destroy_all
        existing = tenant.tenant_phrases.pluck(:phrase_id)
        added = visible - existing
        added.each_with_index do |pid, i|
          tenant.tenant_phrases.create!(phrase_id: pid, position: existing.size + i)
        end
        # Reset cursor when the pool composition changes so rotation
        # restarts cleanly.
        if existing.sort != visible.sort
          tenant.update_columns(phrase_rotation_index: 0)
        end
      end
    end
  end
end
