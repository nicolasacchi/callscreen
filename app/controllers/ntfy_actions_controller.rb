# Endpoints called from ntfy notification action buttons. The notification
# embeds a per-call signed token (see NtfyActionToken); tapping a button
# fires a POST here. No Devise session — the token is the only credential.
# ntfy shows any non-2xx answer as an error on the owner's phone.
class NtfyActionsController < ApplicationController
  protect_from_forgery with: :null_session

  ACTIVE_SPAM_FLOW_STATES = %w[spam_disclose_playing troll_playing].freeze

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
        abort_active_spam_response(call)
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
      call.update!(status: :legit)
      audit!(call, "mark_legit")
      abort_active_spam_response(call)
      # Clearing this call alone would leave the next ones rejected, unannounced.
      head :unprocessable_content unless unblock(call)
    end
  end

  def mark_spam
    with_authorized_call("mark_spam") do |call|
      # Persist the spam signal against a Contact so the learning loop and the
      # per-caller history pick it up.
      contact = call.contact || call.tenant.contacts.find_or_create_by!(phone: call.from_number)
      call.update!(status: :spam)
      call.update!(contact: contact) if call.contact_id.nil?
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

  # Sends a blocked number back to the assistant. False when it stays blocked.
  def unblock(call)
    contact = call.contact || call.tenant.contacts.find_by(phone: call.from_number)
    return true unless contact && (contact.blacklisted? || auto_blocked?(contact))
    ContactPolicySetter.call(tenant: call.tenant, phone: call.from_number, policy: "screen", source: "ntfy").ok?
  end

  # The local flag can miss an automatic block that is still on its way to the
  # address book. Unless the owner has let the number through since.
  def auto_blocked?(contact)
    return false if contact.whitelisted?
    decision = AuditLog.where(action: ContactPolicySetter::AUDIT_ACTION, subject_type: "Contact", subject_id: contact.id)
                       .order(:created_at, :id).last
    decision.present? && decision.metadata.values_at("policy", "source") == %w[block auto_blacklist]
  end

  # A caller the owner clears while the spam response still plays must not keep
  # listening to it.
  def abort_active_spam_response(call)
    return unless ACTIVE_SPAM_FLOW_STATES.include?(call.flow_state)
    return if call.call_control_id.blank?
    CallControlClient.new.hangup(call.call_control_id)
    call.update!(flow_state: "done")
  end

  def audit!(call, action_name, **metadata)
    AuditLog.record(action: action_name, subject: call, tenant: call.tenant,
                    **metadata, source: "ntfy", from: call.from_number)
  end
end
