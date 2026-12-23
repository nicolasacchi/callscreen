module Admin
  module CallingHelper
    # What rejected a call that no choice of the operator's decided.
    BLOCK_SOURCES = %w[railsdav blacklist rule rate_limit spam_db_global].freeze

    def call_policy_label(policy)
      t("admin.calling.choices.#{policy}.label")
    end

    def call_policy_source(current)
      t("admin.calling.sources.#{current.source}", group: current.group, addressbook: current.addressbook)
    end

    # From the local copy: a live lookup for every row would be too slow.
    def contact_policy_badge(contact)
      if contact.blacklisted?
        tag.span(call_policy_label("block"), class: "badge badge-spam")
      elsif contact.whitelisted?
        tag.span(call_policy_label("allow"), class: "badge badge-legit")
      end
    end

    # One or two sentences on why a call went the way it did; empty for calls
    # from before `routing` was recorded.
    def routing_explanation(call)
      routing = call.routing
      return [] if routing.blank?
      [ t("admin.calling.routing.#{routing_outcome(call, routing)}"), routing_reason(call, routing) ].compact
    end

    private

    def routing_outcome(call, routing)
      return "ring.#{routing["ring"]}" if routing["ring"].present?

      case routing["disposition"]
      when "ring" then "ring.ringing"
      when "voicemail"
        return "voicemail.#{routing["ring_skip"]}" if routing["ring_skip"].present?
        return "voicemail.quiet" if silenced?(call, routing)
        let_through?(call, routing) ? "voicemail.could_not_ring" : "voicemail.chosen"
      else routing["disposition"]
      end
    end

    def routing_reason(call, routing)
      basis = routing["basis"]
      if basis.present?
        return t("admin.calling.basis.#{basis}", group: routing["group"],
                                                 choice: call_policy_label(routed_policy(call, routing)))
      end
      source = call.ai_classification_source
      t("admin.calling.blocked.#{source}") if routing["disposition"] == "spam" && BLOCK_SOURCES.include?(source)
    end

    # The choice behind the outcome: a call that went to voicemail because the
    # phone could not ring was still one to let through.
    def routed_policy(call, routing)
      case routing["disposition"]
      when "spam"   then "block"
      when "screen" then "screen"
      when "ring"   then "allow"
      else silenced?(call, routing) || let_through?(call, routing) ? "allow" : "voicemail"
      end
    end

    # A voicemail call that was meant to ring the phone. Without a ring_skip the
    # phone network refused to ring it.
    def let_through?(call, routing)
      routing["ring"].present? || routing["ring_skip"].present? ||
        %w[whitelist rule mode].include?(routing["basis"]) || call.external_policy == "allow"
    end

    # Quiet hours only hold back calls let through by the address book as a
    # whole; a book that always sends to voicemail does so in quiet hours too.
    def silenced?(call, routing)
      routing["mode"] == "quiet" && routing["basis"] == "addressbook" && call.external_policy != "voicemail"
    end
  end
end
