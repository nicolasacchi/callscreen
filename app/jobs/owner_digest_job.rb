# Pushes the summary of the seven days before `upto` to one owner, once a week.
class OwnerDigestJob < ApplicationJob
  queue_as :notifications

  # Nothing here is urgent: wait out a push server that is down for a while.
  retry_on NtfyNotifier::DeliveryError, wait: 30.minutes, attempts: 6 do |_job, error|
    Rails.logger.error("OwnerDigestJob gave up: #{error.message}")
  end

  PERIOD = 7.days
  MAX_REPEAT_CALLERS = 5
  # Every status a call with something to listen to can end in: "unknown" is a
  # silent recording and "spam" is not a message.
  MESSAGE_STATUSES = %w[legit uncertain completed voicemail].freeze

  def perform(owner_id, upto)
    owner = Tenant.active.find_by(id: owner_id)
    return unless owner && push_address?(owner)
    calls = owner.calls.where(created_at: (upto - PERIOD)..upto).includes(:contact).to_a
    return if calls.empty?

    week = upto.to_date.beginning_of_week.iso8601
    return unless claim(owner, week)
    return if I18n.with_locale(owner.admin_locale) { push_digest(owner, calls) }

    release(owner, week)
    raise NtfyNotifier::DeliveryError, "weekly digest for owner #{owner.id} was not delivered"
  end

  private

  # Taken before the push and given back when it fails, like NotifiableClaim:
  # of two runs for the same week only one sends.
  def claim(owner, week)
    key = sent_key(owner)
    Setting.find_or_create_by!(key: key)
    Setting.where(key: key).where("value IS NULL OR value <> ?", week).update_all(value: week).positive?
  end

  def release(owner, week)
    Setting.where(key: sent_key(owner), value: week).update_all(value: nil)
  end

  def sent_key(owner) = "weekly_digest_sent_#{owner.id}"

  # Without an address of their own, only the default owner is reached through
  # NTFY_URL: it is the operator's phone, and this names other people's callers.
  def push_address?(owner)
    return owner.default? && ENV["NTFY_URL"].present? if owner.ntfy_url.blank?
    owner.ntfy_url != "disabled"
  end

  def push_digest(owner, calls)
    NtfyNotifier.notify(
      title: I18n.t("digest.title", count: calls.size),
      message: message(calls),
      tags: [ "bar_chart" ],
      url: owner.ntfy_url,
      tenant_priority: owner.ntfy_priority,
      click: "#{NtfyNotifier.app_url}/admin/calls"
    )
  end

  def message(calls)
    lines = [
      I18n.t("digest.let_through", count: calls.count { |call| call.routing_disposition == "ring" }),
      I18n.t("digest.messages", count: calls.count { |call| left_message?(call) }),
      I18n.t("digest.screened", count: calls.count { |call| call.routing_disposition == "screen" }),
      I18n.t("digest.spam", count: calls.count(&:spam?))
    ]
    repeat = repeat_callers(calls)
    lines.push(I18n.t("digest.repeat_callers"), *repeat) if repeat.any?
    cost = ActiveSupport::NumberHelper.number_to_currency(calls.sum(&:total_cost_usd), unit: "$", precision: 2)
    lines << I18n.t("digest.cost", amount: cost)
    lines.join("\n")
  end

  def left_message?(call)
    call.recording_url.present? && MESSAGE_STATUSES.include?(call.status)
  end

  # People still trying to reach the owner: several calls, no message, never
  # answered. A withheld number is not one person.
  def repeat_callers(calls)
    calls.group_by(&:from_number).values
         .select { |theirs| theirs.many? && theirs.none? { |call| settled?(call) } && theirs.first.listable_number? }
         .sort_by { |theirs| [ -theirs.size, theirs.first.from_number ] }
         .first(MAX_REPEAT_CALLERS)
         .map { |theirs| "• #{theirs.first.contact_name.squish.truncate(60)} (#{theirs.size})" }
  end

  def settled?(call)
    call.spam? || left_message?(call) || call.ring_result == "answered"
  end
end
