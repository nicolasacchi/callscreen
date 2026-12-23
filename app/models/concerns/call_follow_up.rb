# Calls the owner still has to do something about: somebody left a message or
# spoke to the assistant, and it is not settled yet.
#
# `handled_at` says the owner is done. A call also leaves the list by itself:
# - somebody answered a later call from that number: worked out when reading;
# - the owner blocked the number: worked out when reading, so unblocking brings
#   its messages back. An automatic block does not count: nobody has decided;
# - the owner marked a call of that number as spam: the marked call and the
#   others get the same `handled_at`, so NotSpam can open them all again.
module CallFollowUp
  extend ActiveSupport::Concern

  WINDOW = 14.days
  # Every status a call can have when somebody spoke. "failed" is a message whose
  # audio got lost: all the more reason to call back.
  MESSAGE_STATUSES = %w[legit uncertain completed voicemail failed].freeze

  # Withheld callers are many people: each of their calls stands for itself.
  # Every number that identifies somebody is stored with its country code.
  def self.caller_key(call_id, number) = number.to_s.start_with?("+") ? number : call_id

  included do
    # Open or not: what the owner could have to do something about. A blank
    # transcript is a recording in which nobody spoke.
    #
    # The console counts these on every page. The answered calls are therefore
    # gathered once, not searched again for each message.
    scope :needing_owner, lambda {
      where(status: MESSAGE_STATUSES, created_at: WINDOW.ago..)
        .where.not(recording_url: [ nil, "" ])
        .where("calls.voicemail_transcript IS NULL OR calls.voicemail_transcript <> ''")
        .where(<<~SQL.squish, since: WINDOW.ago)
          NOT EXISTS (
            SELECT 1 FROM (
              SELECT tenant_id, from_number, MAX(created_at) AS answered_at FROM calls
              WHERE created_at >= :since AND from_number LIKE '+%'
                AND billable_seconds > 0 AND json_extract(routing, '$.ring') = 'answered'
              GROUP BY tenant_id, from_number
            ) AS last_talk
            WHERE last_talk.tenant_id = calls.tenant_id AND last_talk.from_number = calls.from_number
              AND last_talk.answered_at > calls.created_at
          )
        SQL
        .where(<<~SQL.squish)
          NOT EXISTS (
            SELECT 1 FROM contacts AS blocked
            WHERE blocked.tenant_id = calls.tenant_id AND blocked.phone = calls.from_number AND blocked.blacklisted
              AND COALESCE((
                SELECT json_extract(choice.metadata, '$.source') FROM audit_logs AS choice
                WHERE choice.subject_type = 'Contact' AND choice.subject_id = blocked.id
                  AND choice.action = 'set_call_policy'
                ORDER BY choice.id DESC LIMIT 1
              ), '') <> 'auto_blacklist'
          )
        SQL
    }
    scope :to_follow_up, -> { needing_owner.where(handled_at: nil) }

    after_update :settle_spam_caller!, if: :marked_as_spam_by_owner?
  end

  class_methods do
    # One entry per caller: their open calls, newest first. The caller who
    # called last comes first.
    def follow_up_entries
      to_follow_up.includes(:contact, :tenant).order(created_at: :desc, id: :desc)
                  .group_by { |call| [ call.tenant_id, CallFollowUp.caller_key(call.id, call.from_number) ] }.values
    end

    # How many entries the list has.
    def follow_up_count
      to_follow_up.pluck(:tenant_id, :id, :from_number)
                  .uniq { |tenant_id, id, number| [ tenant_id, CallFollowUp.caller_key(id, number) ] }.size
    end
  end

  # Settles this call and the caller's earlier open ones. A newer one stays open:
  # it may have arrived after the page or the push whose button was tapped.
  def handle!(at: Time.current)
    ids = calls_of_caller.to_follow_up.where(created_at: ..created_at).pluck(:id)
    Call.where(id: [ id, *ids ], handled_at: nil).update_all(handled_at: at)
    reload
  end

  # Takes back handle!, for all the calls that were settled with this one.
  def reopen!
    return self if handled_at.nil?
    calls_of_caller.where(handled_at: handled_at).update_all(handled_at: nil)
    reload
  end

  # The owner says this caller is spam. Runs by itself when that changes the
  # status; to be called when the call was already stored as spam.
  def settle_spam_caller!
    now = Time.current
    settled = calls_of_caller.to_follow_up.update_all(handled_at: now)
    update_columns(handled_at: now) if settled.positive? && handled_at.nil?
  end

  def to_follow_up? = Call.to_follow_up.exists?(id)

  # Settled by the owner, and open again after reopen!.
  def reopenable? = handled_at.present? && Call.needing_owner.exists?(id)

  def left_message?
    recording_url.present? && MESSAGE_STATUSES.include?(status) && voicemail_transcript != ""
  end

  # One line of what the caller wants, in the current language.
  def follow_up_reason(length: 160)
    words = ai_summary || voicemail_transcript.presence || screening_transcript.presence
    return words.gsub(/[[:cntrl:]]/, " ").squish.truncate(length) if words
    I18n.t(recording_lost? ? "follow_up.message_lost" : "follow_up.listen")
  end

  private

  def calls_of_caller
    calls = Call.where(tenant_id: tenant_id)
    CallFollowUp.caller_key(id, from_number) == id ? calls.where(id: id) : calls.where(from_number: from_number)
  end

  # A verdict of the assistant or of a list comes with its source in the same
  # write; the owner's own does not.
  def marked_as_spam_by_owner?
    saved_change_to_status? && spam? && !saved_change_to_ai_classification_source?
  end
end
