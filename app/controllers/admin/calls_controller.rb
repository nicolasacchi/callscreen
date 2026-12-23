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

    # Callers who left a message and still wait for the owner.
    def to_call_back
      @entries = viewing_tenant.calls.follow_up_entries
      # The call just settled here, for the undo button.
      @done = viewing_tenant.calls.where.not(handled_at: nil).find_by(id: params[:done]) if params[:done].present?
    end

    def handled
      call = viewing_tenant.calls.find(params[:id])
      undo = params[:undo] == "1"
      undo ? call.reopen! : call.handle!
      audit(undo ? "reopen_call" : "handle_call", call, from: call.from_number)

      if params[:list] == "1"
        redirect_to to_call_back_admin_calls_path(done: (call.id unless undo))
      else
        redirect_to admin_call_path(call), notice: t(undo ? "follow_up.reopened" : "follow_up.marked_handled")
      end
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
      message = NotSpam.call(call, actor: current_tenant) ? { notice: "marked_legit" } : { alert: "still_blocked" }
      redirect_to admin_call_path(call), **message.transform_values { |key| t("admin.calls.flash.#{key}") }
    end

    def call_policy
      call = viewing_tenant.calls.find(params[:id])
      result = set_call_policy(call.from_number)
      record_verdict(call, result.contact) if result.ok?
      redirect_to admin_call_path(call), **call_policy_flash(result)
    end

    # CleanupRecordingsJob leaves the call alone while kept_at is set.
    def keep
      call = viewing_tenant.calls.find(params[:id])
      if params[:undo].present?
        call.update!(kept_at: nil)
        audit("unkeep_call", call)
        redirect_to admin_call_path(call), notice: t("admin.calls.flash.unkept")
      else
        call.update!(kept_at: call.kept_at || Time.current)
        audit("keep_call", call)
        redirect_to admin_call_path(call), notice: t("admin.calls.flash.kept")
      end
    end

    def destroy
      call = viewing_tenant.calls.find(params[:id])
      if CallEraser.call(call, actor: current_tenant)
        redirect_to admin_calls_path, status: :see_other, notice: t("admin.calls.flash.deleted")
      else
        redirect_to admin_call_path(call), status: :see_other, alert: t("admin.calls.flash.in_progress")
      end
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
