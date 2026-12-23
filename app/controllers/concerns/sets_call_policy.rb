# Shared by the contact page and the call page, which show the same control
# (admin/shared/_call_policy).
module SetsCallPolicy
  extend ActiveSupport::Concern

  private

  def set_call_policy(phone)
    ContactPolicySetter.call(tenant: viewing_tenant, phone: phone, policy: params[:policy],
                             source: "console", actor: current_tenant)
  end

  def call_policy_flash(result)
    return { alert: t("admin.calling.flash.#{result.error}") } unless result.ok?
    choice = t("admin.calling.choices.#{params[:policy]}.label")
    { notice: t("admin.calling.flash.#{result.pending? ? "pending" : "saved"}", choice: choice) }
  end
end
