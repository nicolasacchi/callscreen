module Admin
  class CallsController < BaseController
    def index
      scope = viewing_tenant.calls.recent.includes(:contact)
      scope = scope.where(status: params[:status]) if params[:status].present?
      if params[:q].present?
        like = ActiveRecord::Base.sanitize_sql_like(params[:q].to_s, "!")
        scope = scope.left_joins(:contact).where(<<~SQL.squish, like: "%#{like}%")
          calls.from_number LIKE :like ESCAPE '!'
          OR contacts.name LIKE :like ESCAPE '!'
          OR calls.screening_transcript LIKE :like ESCAPE '!'
          OR calls.voicemail_transcript LIKE :like ESCAPE '!'
        SQL
      end
      @calls = paginate(scope)
    end

    def show
      @call = viewing_tenant.calls.find(params[:id])
    end

    def mark_spam
      call = viewing_tenant.calls.find(params[:id])
      call.update!(status: :spam)
      audit("mark_spam", call, from: call.from_number)
      ReportSpamGloballyJob.maybe_enqueue(call) # opt-in cross-tenant share (P2-7)
      redirect_to admin_call_path(call), notice: t("admin.calls.flash.marked_spam")
    end

    def mark_legit
      call = viewing_tenant.calls.find(params[:id])
      call.update!(status: :legit)
      audit("mark_legit", call, from: call.from_number)
      redirect_to admin_call_path(call), notice: t("admin.calls.flash.marked_legit")
    end

    def block_number
      call = viewing_tenant.calls.find(params[:id])
      return redirect_to(admin_call_path(call), alert: t("admin.calls.flash.unlistable")) unless call.listable_number?
      contact = viewing_tenant.contacts.find_or_create_by!(phone: call.from_number)
      contact.update!(blacklisted: true, whitelisted: false)
      call.update!(status: :spam)
      audit("block_number", call, contact_id: contact.id, from: call.from_number)
      ReportSpamGloballyJob.maybe_enqueue(call) # opt-in cross-tenant share (P2-7)
      redirect_to admin_call_path(call), notice: t("admin.calls.flash.blocked")
    end

    # Mark this caller as trusted: future calls from this number bypass the
    # screening flow entirely and are dialed straight to the tenant's
    # forward_back_number.
    def whitelist_number
      call = viewing_tenant.calls.find(params[:id])
      return redirect_to(admin_call_path(call), alert: t("admin.calls.flash.unlistable")) unless call.listable_number?
      contact = viewing_tenant.contacts.find_or_create_by!(phone: call.from_number)
      contact.update!(whitelisted: true, blacklisted: false)
      audit("whitelist_number", call, contact_id: contact.id, from: call.from_number)
      redirect_to admin_call_path(call), notice: t("admin.calls.flash.trusted", number: call.from_number)
    end

    private

    def audit(action_name, subject, metadata = {})
      AuditLog.record(action: action_name, subject: subject,
                      tenant: viewing_tenant, actor: current_tenant, **metadata)
    end
  end
end
