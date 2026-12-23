# Pushes the summary of the seven days before `upto` to one owner, once a week.
class OwnerDigestJob < ApplicationJob
  include OwnerSummary
  queue_as :notifications

  # Nothing here is urgent: wait out a push server that is down for a while.
  retry_on NtfyNotifier::DeliveryError, wait: 30.minutes, attempts: 6 do |_job, error|
    Rails.logger.error("OwnerDigestJob gave up: #{error.message}")
  end

  SENT_KEY = "weekly_digest_sent".freeze
  PERIOD = 7.days
  MAX_CALLERS = 5
  # A block by the owner. These calls are rejected without a push, so a number
  # blocked by mistake shows up nowhere else.
  OWNER_BLOCK_SOURCES = %w[blacklist railsdav].freeze

  def perform(owner_id, upto)
    owner = Tenant.active.find_by(id: owner_id)
    return unless owner && push_address?(owner)
    calls = owner.calls.where(created_at: (upto - PERIOD)..upto).includes(:contact).to_a
    return if calls.empty?

    once_per_period(owner, upto.to_date.beginning_of_week.iso8601) { push_digest(owner, calls) }
  end

  private

  def push_digest(owner, calls)
    NtfyNotifier.notify(
      title: I18n.t("digest.title", count: calls.size),
      message: message(owner, calls),
      priority: summary_priority(owner),
      url: owner.ntfy_url,
      tenant_priority: owner.ntfy_priority,
      click: "#{NtfyNotifier.app_url}/admin/calls"
    )
  end

  def message(owner, calls)
    open = (calls.map(&:id) & owner.calls.to_follow_up.ids).size
    lines = [
      I18n.t("digest.let_through", count: calls.count { |call| call.routing_disposition == "ring" }),
      I18n.t("digest.messages", count: calls.count(&:left_message?)),
      (I18n.t("digest.still_open", count: open) if open.positive?),
      I18n.t("digest.screened", count: calls.count { |call| call.routing_disposition == "screen" }),
      I18n.t("digest.spam", count: calls.count(&:spam?))
    ].compact
    blocked = blocked_callers(calls)
    lines.push(I18n.t("digest.blocked_callers"), *blocked) if blocked.any?
    repeat = repeat_callers(calls)
    lines.push(I18n.t("digest.repeat_callers"), *repeat) if repeat.any?
    cost = ActiveSupport::NumberHelper.number_to_currency(calls.sum(&:total_cost_usd), unit: "$", precision: 2)
    lines << I18n.t("digest.cost", amount: cost)
    lines.join("\n")
  end

  def blocked_callers(calls)
    rejected = calls.select { |call| call.spam? && OWNER_BLOCK_SOURCES.include?(call.ai_classification_source) }
    named_with_count(rejected.group_by(&:from_number).values)
  end

  # People still trying to reach the owner: several calls, no message, never
  # answered. A withheld number is not one person.
  def repeat_callers(calls)
    named_with_count(calls.group_by(&:from_number).values.select do |theirs|
      theirs.many? && theirs.none? { |call| settled?(call) } && theirs.first.listable_number?
    end)
  end

  # Those who called most, first.
  def named_with_count(callers)
    callers.sort_by { |theirs| [ -theirs.size, theirs.first.from_number.to_s ] }
           .first(MAX_CALLERS)
           .map { |theirs| "• #{CallPushText.new(theirs.first).caller_name} (#{theirs.size})" }
  end

  # Rejected for calling too often is not a verdict: those callers try hardest.
  def settled?(call)
    ClassifierFeedback.spam_verdict?(call) || call.left_message? || call.ring_result == "answered"
  end
end
