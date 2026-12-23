# Pushes about the service itself: they go to the operator's own address
# (ENV["NTFY_URL"]), never to an owner's, in the default owner's language.
module OperatorAlert
  private

  def in_operator_language(&)
    I18n.with_locale(Tenant.default&.admin_locale || I18n.default_locale, &)
  end

  # True when delivered (see NtfyNotifier.notify).
  def alert_operator(title:, message:)
    NtfyNotifier.notify(title: title, message: message, priority: "high", tags: [ "warning" ])
  end
end
