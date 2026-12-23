# Endpoints called from ntfy notification action buttons. The notification
# embeds a per-call signed token (see NtfyActionToken); tapping a button
# fires a POST here. No Devise session — the token is the only credential.
# ntfy shows any non-2xx answer as an error on the owner's phone.
class NtfyActionsController < ApplicationController
  protect_from_forgery with: :null_session

  # What happens from now on when this caller calls.
  def policy
    policy = params[:policy].to_s
    with_authorized_call("policy_#{policy}") do |call|
      result = ContactPolicySetter.call(tenant: call.tenant, phone: call.from_number, policy: policy,
                                        source: "ntfy", name: call.contact&.name)
      next head(:unprocessable_content) unless result.ok?

      # Both rows on the call itself teach the classifier (ClassifierFeedback).
      case policy
      when "allow"
        audit!(call, "whitelist_number", contact_id: result.contact.id)
        EndSpamResponse.call(call)
      when "block"
        audit!(call, "block_number", contact_id: result.contact.id)
        EndUnscreenedCall.call(call)
        call.update!(status: :spam)
        ReportSpamGloballyJob.maybe_enqueue(call) # opt-in cross-tenant share
      end
    end
  end

  def not_spam
    with_authorized_call("not_spam") do |call|
      head :unprocessable_content unless NotSpam.call(call)
    end
  end

  # The owner is done with this call, and with the earlier ones of that caller.
  def handled
    with_authorized_call("handled") do |call|
      call.handle!
      audit!(call, "handle_call")
    end
  end

  def mark_spam
    with_authorized_call("mark_spam") do |call|
      # Persist the spam signal against a Contact so the learning loop and the
      # per-caller history pick it up.
      contact = call.contact || call.tenant.contacts.find_or_create_by!(phone: call.from_number)
      call.update!(status: :spam)
      call.update!(contact: contact) if call.contact_id.nil?
      call.settle_spam_caller!
      audit!(call, "mark_spam", contact_id: contact.id)
      ReportSpamGloballyJob.maybe_enqueue(call) # opt-in cross-tenant share
    end
  end

  def report_spam_globally
    with_authorized_call("report_spam_globally") do |call|
      result = RailsdavSpamReporter.report(
        call.from_number,
        source:   "ntfy_report",
        username: call.tenant&.railsdav_username,
        notes:    call.spam_evidence_note # the AI's WHY enriches the shared DB
      )
      audit!(call, "report_spam_globally",
             railsdav_ack: result[:ok] == true,
             railsdav_error: result[:error])
      call.update!(status: :spam) unless call.spam?
      call.settle_spam_caller!
      head :bad_gateway unless result[:ok]
    end
  end

  private

  # Yields the call the token was issued for; answers 200 unless the block
  # answered otherwise.
  def with_authorized_call(action)
    payload = NtfyActionToken.decode(params[:t])
    return head :unauthorized if payload.empty?
    return head :unauthorized unless payload[:call_id].to_i == params[:call_id].to_i
    return head :unauthorized unless payload[:action].to_s == action

    call = Call.find_by(id: payload[:call_id])
    return head :not_found unless call

    yield call
    head :ok unless performed?
  end

  def audit!(call, action_name, **metadata)
    AuditLog.record(action: action_name, subject: call, tenant: call.tenant,
                    **metadata, source: "ntfy", from: call.from_number)
  end
end
