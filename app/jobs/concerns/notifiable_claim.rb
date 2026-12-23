# The single claim discipline for every job that pushes an ntfy notification
# for a Call (NotifyJob, ScreeningJob.report_terminal_failure,
# TranscribeRecordingJob): atomically claim `notified_at` BEFORE pushing —
# an UPDATE guarded by WHERE notified_at IS NULL, so exactly one concurrent
# claimant wins and a call can't be pushed twice — and RELEASE the claim when
# NtfyNotifier reports the push failed, so a retry can re-attempt instead of
# the push being permanently lost behind a claim nobody clears.
#
# Accepted residual (documented since NotifyJob introduced the pattern): a
# crash between claim and push loses the push — the claim is released only on
# a reported failure, not on a hard kill.
module NotifiableClaim
  extend ActiveSupport::Concern

  class_methods do
    # Atomically set notified_at iff it is currently NULL. True = this caller
    # won the claim and owns the push; false = someone else already notified
    # (or is about to) — send nothing.
    def claim_notification!(call)
      Call.where(id: call.id, notified_at: nil).update_all(notified_at: Time.current).positive?
    end

    # Clear the claim after a FAILED push so a retry can re-attempt.
    def release_notification_claim!(call)
      Call.where(id: call.id).update_all(notified_at: nil)
    end

    # Claim + push in one step: yields only when the claim was won, releases
    # the claim when the block reports failure (NtfyNotifier.notify == false).
    # Returns true when the push went out or another claimant owns the call
    # (nothing to do); false when the push failed — the caller then decides
    # whether to raise for a retry (NotifyJob) or just leave the claim
    # released (terminal-failure handlers, which are already the last stop).
    def push_notification_once(call)
      return true unless claim_notification!(call)
      return true if yield
      release_notification_claim!(call)
      false
    end
  end

  private

  def push_notification_once(call, &)
    self.class.push_notification_once(call, &)
  end
end
