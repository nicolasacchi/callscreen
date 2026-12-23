# Sunday evening: one OwnerDigestJob per owner, so a push address that fails
# holds up nobody else's digest.
class WeeklyDigestJob < ApplicationJob
  queue_as :notifications

  def perform
    # When it was due, not when a stalled worker got to it: this decides which
    # week the digest belongs to.
    upto = enqueued_at&.in_time_zone || Time.current
    Tenant.active.ids.each { |owner_id| OwnerDigestJob.perform_later(owner_id, upto) }
  end
end
