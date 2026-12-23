# Once a day, at the hour the owner chose: who is still waiting to be called back.
class OwnerFollowUpReminderJob < ApplicationJob
  include OwnerSummary

  queue_as :notifications

  retry_on NtfyNotifier::DeliveryError, wait: 10.minutes, attempts: 4 do |_job, error|
    Rails.logger.error("OwnerFollowUpReminderJob gave up: #{error.message}")
  end

  SENT_KEY = "follow_up_reminder_sent".freeze
  # The run at the hour itself is lost when the app restarts just then; a later
  # one makes up for it, but not in the middle of the night.
  CATCH_UP = 3.hours
  # After that many reminders about a call the owner has decided not to call back.
  EVENINGS = 3
  MAX_NAMES = 3

  def perform(owner_id)
    owner = Tenant.active.find_by(id: owner_id)
    return unless owner&.follow_up_hour && push_address?(owner)
    due = last_due(owner)
    return unless due > CATCH_UP.ago

    once_per_period(owner, due.to_date.iso8601) do
      # Up to the hour itself: what came later is tomorrow's, so a late run does
      # not add a fourth evening.
      entries = owner.calls.where(created_at: (due - EVENINGS.days)...due).follow_up_entries
      entries.empty? || remind(owner, entries)
    end
  end

  private

  # The last time the owner's clock struck the hour. When daylight saving skips
  # it, the clock goes straight to the next one, and `change` does too.
  def last_due(owner)
    now = owner.local_time
    today = now.change(hour: owner.follow_up_hour)
    today > now ? (now - 1.day).change(hour: owner.follow_up_hour) : today
  end

  def remind(owner, entries)
    named = entries.first(MAX_NAMES)
    lines = named.map { |calls| waiting_lines(calls.first) }
    others = entries.size - named.size
    lines << I18n.t("follow_up.reminder.others", count: others) if others.positive?

    NtfyNotifier.notify(
      title: I18n.t("follow_up.reminder.title", count: entries.size),
      message: lines.join("\n"),
      priority: summary_priority(owner),
      url: owner.ntfy_url,
      tenant_priority: owner.ntfy_priority,
      click: "#{NtfyNotifier.app_url}/admin/calls/to_call_back"
    )
  end

  # A number alone says little: what is known or claimed about a stranger goes
  # beside it, and the reason below.
  def waiting_lines(call)
    text     = CallPushText.new(call)
    identity = text.identity_lines
    reason   = call.follow_up_reason(length: 100)
    return "• #{text.caller_name}: #{reason}" if identity.empty?
    "• #{[ text.caller_name, *identity ].join(" · ")}\n  #{reason}"
  end
end
