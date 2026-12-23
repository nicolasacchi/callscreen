module Admin
  class CallsController < BaseController
    include SetsCallPolicy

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
      @call_policy = CurrentCallPolicy.for(tenant: viewing_tenant, phone: @call.from_number)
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

    def call_policy
      call = viewing_tenant.calls.find(params[:id])
      result = set_call_policy(call.from_number)
      record_verdict(call, result.contact) if result.ok?
      redirect_to admin_call_path(call), **call_policy_flash(result)
    end

    private

    # Blocking or letting through somebody from a call also says what that call
    # was; ClassifierFeedback learns from these entries.
    def record_verdict(call, contact)
      case params[:policy]
      when "block"
        EndUnscreenedCall.call(call)
        call.update!(status: :spam)
        audit("block_number", call, contact_id: contact.id, from: call.from_number)
        ReportSpamGloballyJob.maybe_enqueue(call) # opt-in cross-tenant share (P2-7)
      when "allow"
        audit("whitelist_number", call, contact_id: contact.id, from: call.from_number)
      end
    end

    def audit(action_name, subject, metadata = {})
      AuditLog.record(action: action_name, subject: subject,
                      tenant: viewing_tenant, actor: current_tenant, **metadata)
    end
  end
end
