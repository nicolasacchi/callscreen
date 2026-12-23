# Asks SpamClassifier about a screened call, with everything the owner's earlier
# corrections and the address book say about the caller.
class CallClassification
  # Below this confidence a "spam" verdict is not acted on.
  def self.sensitivity(tenant)
    tenant.spam_sensitivity || Setting.get("spam_sensitivity").to_f
  end

  # See SpamClassifier#classify.
  def self.for(call, transcript)
    new(call).classify(transcript)
  end

  # A verdict as columns of Call.
  def self.attributes(result)
    tokens_in, tokens_out = result.values_at("tokens_in", "tokens_out")
    {
      ai_classification: result.except("tokens_in", "tokens_out"),
      ai_classification_source: "llm",
      moonshot_tokens_in: tokens_in,
      moonshot_tokens_out: tokens_out,
      moonshot_cost_usd: Pricing.moonshot_usd(tokens_in, tokens_out)
    }
  end

  def initialize(call)
    @call = call
  end

  def classify(transcript)
    tenant = @call.tenant
    # Feed the classifier this tenant's operator corrections (few-shot) + a
    # per-caller history hint, so manual feedback compounds (P2-2).
    feedback = ClassifierFeedback.for(tenant: tenant, contact: @call.contact)
    hints = [ railsdav_identity_hint, feedback.contact_hint, attestation_hint ].compact.join(" ")
    SpamClassifier.new(transcript, from_number: @call.from_number,
                       sensitivity: self.class.sensitivity(tenant),
                       examples: feedback.examples,
                       contact_hint: hints.presence,
                       summary_locale: tenant.admin_locale).classify
  end

  private

  # Soft legitimacy context from the operator's address book (railsdav snapshot
  # persisted at call.initiated): a caller the operator has SAVED — especially
  # one filed into groups — is much less likely to be spam. We pass the FACT +
  # group count, never the raw group names, since contact_hint lands in the
  # trusted system prompt (raw vCard CATEGORIES there would be an injection
  # surface). Only fires for a matched contact; policy=allow already bypasses
  # screening upstream, so this only colours the borderline policy=screen ones.
  # An auto-captured caller (origin=caller) was never saved by the operator —
  # railsdav created it from the caller's own claim — so it earns no hint. A
  # family match carries no contact_id (another user's ids are not exposed) and
  # gets its own, weaker, wording.
  def railsdav_identity_hint
    meta = @call.external_lookup_meta
    return nil unless meta.is_a?(Hash)
    return nil if meta["origin"] == "caller"
    return "Contesto: il numero è nella rubrica di un familiare dell'operatore." if @call.family_contact?
    return nil unless meta["contact_id"].present?
    groups = Array(meta["groups"]).reject(&:blank?)
    note = "Contesto: il numero è tra i contatti salvati in rubrica dall'operatore"
    note += " (#{groups.size} gruppo/i)" if groups.any?
    "#{note}."
  end

  # Soft anti-spoofing hint from STIR/SHAKEN attestation (P2-5). Never a hard
  # block — carrier-forwarded calls (the common path here) strip attestation.
  def attestation_hint
    att = @call.attestation.to_s.strip
    return nil if att.blank?
    if att.casecmp("A").zero? || att.downcase.include?("passed")
      "Caller ID attestation: #{att} (carrier-verified — spoofing unlikely)."
    else
      "Caller ID attestation: #{att} (NOT fully verified — the number may be spoofed)."
    end
  end
end
