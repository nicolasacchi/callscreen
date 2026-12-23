# Every hour: one OwnerFollowUpReminderJob per owner who wants the evening
# reminder, so a push address that fails holds up nobody else's.
class FollowUpReminderJob < ApplicationJob
  queue_as :notifications

  def perform
    Tenant.active.where.not(follow_up_hour: nil).ids.each { |owner_id| OwnerFollowUpReminderJob.perform_later(owner_id) }
  end
end
