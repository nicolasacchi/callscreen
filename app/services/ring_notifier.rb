# Says who is calling while the owner's phone rings: the ringing phone itself
# only shows the number that forwards the call.
class RingNotifier
  # Runs inside the webhook that connects the call.
  TIMEOUT_SECS = 3

  # True when ntfy accepted the push or the owner wants none; false when it did
  # not go out. Never raises: a push must not break the call it is about.
  def self.push(call)
    text  = CallPushText.new(call)
    lines = text.caller_lines
    lines << text.t(:open_mode_ringing) if text.open_mode?

    NtfyNotifier.notify(
      title: text.t(:ringing, caller: text.caller_name), message: lines.join("\n"),
      priority: "high", tags: [ "telephone_receiver" ],
      url: call.tenant.ntfy_url, tenant_priority: call.tenant.ntfy_priority,
      call: call, buttons: NtfyCallButtons.while_ringing(call), timeout: TIMEOUT_SECS
    )
  rescue StandardError => e
    Rails.logger.error("RingNotifier failed for call #{call&.id}: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
    false
  end
end
