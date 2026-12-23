# A push that sums something up for one owner, once per period (a week, an
# evening). The including job defines SENT_KEY.
module OwnerSummary
  private

  # Without an address of their own, only the default owner is reached through
  # NTFY_URL: it is the operator's phone, and this names other people's callers.
  def push_address?(owner)
    return owner.default? && ENV["NTFY_URL"].present? if owner.ntfy_url.blank?
    owner.ntfy_url != "disabled"
  end

  # A run that was late or tried again can end up in the owner's quiet hours. Then
  # the push arrives without a sound, as NotifyJob's do.
  def summary_priority(owner)
    "low" if owner.current_call_mode == "quiet"
  end

  # Yields in the owner's language, at most once per period. The block returns
  # false when the push did not go out: then the period is free again, and the
  # job fails so that it is retried.
  def once_per_period(owner, period)
    return unless claim(owner, period)
    return if I18n.with_locale(owner.admin_locale) { yield }

    release(owner, period)
    raise NtfyNotifier::DeliveryError, "push for owner #{owner.id} was not delivered"
  end

  # Taken before the push and given back when it fails, like NotifiableClaim:
  # of two runs for the same period only one sends, also after a restart.
  def claim(owner, period)
    key = sent_key(owner)
    Setting.find_or_create_by!(key: key)
    Setting.where(key: key).where("value IS NULL OR value <> ?", period).update_all(value: period).positive?
  end

  def release(owner, period)
    Setting.where(key: sent_key(owner), value: period).update_all(value: nil)
  end

  def sent_key(owner) = "#{self.class::SENT_KEY}_#{owner.id}"
end
