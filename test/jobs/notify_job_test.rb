require "test_helper"

class NotifyJobTest < ActiveJob::TestCase
  setup do
    @ntfy_url = ENV["NTFY_URL"]
    stub_request(:post, @ntfy_url).to_return(status: 200, body: "")
  end

  test "spam call sends low-priority spam notification using contact name" do
    call = calls(:spam_completed)
    call.update!(notified_at: nil)
    # spammer fixture has no name → fallback to from_number in the title
    assert_nil call.contact.name

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      req.headers["Title"].to_s.include?("Spam") &&
        req.headers["Title"].to_s.include?(call.from_number) &&
        req.body.to_s.include?("Da: #{call.from_number}")
    end
    assert_not_nil call.reload.notified_at
  end

  test "spam message renders the confidence percentage" do
    call = calls(:spam_completed)
    call.update!(notified_at: nil,
                 ai_classification: { "classification" => "spam", "confidence" => 0.9, "reason" => "x" })
    NotifyJob.new.perform(call.id)
    assert_requested :post, @ntfy_url do |req|
      req.body.to_s.include?("Confidenza: 90%")
    end
  end

  test "legit message renders the confidence suffix" do
    call = calls(:spam_completed)
    call.update!(notified_at: nil, status: :legit,
                 ai_classification: { "classification" => "legit", "confidence" => 0.75, "reason" => "x" })
    NotifyJob.new.perform(call.id)
    assert_requested :post, @ntfy_url do |req|
      req.body.to_s.include?("(75%)")
    end
  end

  test "includes the ai_summary TL;DR line when present (P2-3)" do
    call = calls(:spam_completed)
    call.update!(notified_at: nil,
                 ai_classification: { "classification" => "spam", "confidence" => 0.9,
                                      "reason" => "robocall", "summary" => "Telemarketing energia." })
    NotifyJob.new.perform(call.id)
    assert_requested :post, @ntfy_url do |req|
      req.body.to_s.include?("Telemarketing energia.")
    end
  end

  test "spam notification uses contact.name in title when present" do
    call = calls(:spam_completed)
    call.contact.update!(name: "Mario Spam")
    call.update!(notified_at: nil)

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      req.headers["Title"].to_s == "📵 Spam: Mario Spam" &&
        req.body.to_s.include?("Da: #{call.from_number}")
    end
  end

  test "legit call sends high-priority notification using contact name" do
    call = calls(:legit_completed)
    call.update!(notified_at: nil, status: :legit)
    assert_equal "Mario Rossi", call.contact.name

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      req.headers["Title"].to_s == "📞 Da Mario Rossi" &&
        req.headers["Priority"].to_s == "high" &&
        req.body.to_s.include?("Da: #{call.from_number}")
    end
  end

  test "unknown status WITH a recording (silent caller) sends question-tagged notification" do
    call = calls(:legit_completed)
    call.update!(notified_at: nil, status: :unknown,
                 recording_url: "https://api.telnyx.com/v2/recordings/x/download.wav")

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      req.headers["Title"].to_s.start_with?("❓ Sconosciuto:") &&
        req.headers["Priority"].to_s == "default" &&
        req.body.to_s.include?("Il chiamante non ha detto nulla.") &&
        req.body.to_s.include?("Da: #{call.from_number}")
    end
  end

  test "unknown status with NO recording (abandoned at screening) sends a low-priority missed-call push" do
    call = calls(:legit_completed)
    call.update!(notified_at: nil, status: :unknown, recording_url: nil)

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      req.headers["Title"].to_s.include?("persa") &&
        req.headers["Priority"].to_s == "low" &&
        req.body.to_s.include?("riagganciato durante lo screening") &&
        req.body.to_s.include?("Da: #{call.from_number}")
    end
  end

  test "runs on the dedicated :notifications queue, never stalled behind ScreeningJob" do
    assert_equal "notifications", NotifyJob.new(0).queue_name
  end

  test "is idempotent: skips when already notified" do
    call = calls(:spam_completed)
    call.update!(notified_at: 5.minutes.ago)

    NotifyJob.new.perform(call.id)

    assert_not_requested :post, @ntfy_url
  end

  test "duplicate enqueues push exactly once (atomic notified_at claim)" do
    call = calls(:spam_completed)
    call.update!(notified_at: nil)

    NotifyJob.new.perform(call.id)
    NotifyJob.new.perform(call.id)

    # Second run loses the claim (notified_at already set) and sends nothing.
    assert_requested :post, @ntfy_url, times: 1
  end

  test "uncertain status is triaged, not shown as a clean high-priority legit call" do
    call = calls(:legit_completed)
    call.update!(notified_at: nil, status: :uncertain,
                 ai_classification: { "classification" => "spam", "confidence" => 0.4, "reason" => "forse" })

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      req.headers["Title"].to_s.start_with?("⚠️ Incerto:") &&
        req.headers["Priority"].to_s == "default" &&
        req.headers["Tags"].to_s.include?("question") &&
        req.body.to_s.include?("possibile spam")
    end
  end

  test "a failed push releases the notified_at claim and raises so it retries" do
    call = calls(:spam_completed)
    call.update!(notified_at: nil)
    stub_request(:post, @ntfy_url).to_return(status: 503, body: "boom")

    assert_raises(NtfyNotifier::DeliveryError) { NotifyJob.new.perform(call.id) }
    assert_nil call.reload.notified_at, "claim must be released so the retry re-attempts"
  end

  # === Identity lines (auto-captured callers, family books, declared identity) ===

  test "an auto-captured caller is shown as an unverified possible identity plus what they declared" do
    call = unnamed_caller_call(
      status: :legit,
      external_lookup_meta: { "policy" => "screen", "contact_id" => 9, "via" => "own",
                              "origin" => "caller", "name" => "Idraulica Rossi Srl" },
      ai_classification: { "classification" => "legit", "confidence" => 0.8, "reason" => "x",
                           "caller_name" => "Mario Rossi", "caller_org" => "Idraulica Rossi" }
    )

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      lines = body_lines(req)
      lines[0] == "Da: #{call.from_number}" &&
        lines[1] == "Possibile identità (non verificata): Idraulica Rossi Srl" &&
        lines[2] == "Si presenta come: Mario Rossi — Idraulica Rossi"
    end
  end

  test "a family-book match names the family member on an uncertain call" do
    call = calls(:legit_completed) # contact "Mario Rossi": the adopted, shown name
    call.update!(notified_at: nil, status: :uncertain,
                 external_lookup_meta: { "policy" => "screen", "via" => "family",
                                         "family_member" => "anna", "name" => "Mario Rossi" },
                 ai_classification: { "classification" => "spam", "confidence" => 0.4, "reason" => "forse",
                                      "caller_name" => "Mario" })

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      lines = body_lines(req)
      lines[0] == "Da: #{call.from_number}" &&
        lines[1] == "In rubrica di un familiare (anna)" &&
        lines.none? { |l| l.start_with?("Possibile identità") } &&
        lines.none? { |l| l.start_with?("Si presenta come") } # a verified contact name is already in the title
    end
  end

  test "a classifier outage is reported as unavailable, not as a 0% spam suspicion" do
    call = unnamed_caller_call(
      status: :uncertain, screening_transcript: "Buongiorno, chiamo per la caldaia",
      ai_classification: { "classification" => "uncertain", "confidence" => 0.0, "reason" => "LLM timeout", "error" => true }
    )

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      lines = body_lines(req)
      lines.include?("Classificazione AI non disponibile.") &&
        lines.include?("Motivo: LLM timeout") &&
        lines.none? { |l| l.match?(/possibile spam|Confidenza/) }
    end
  end

  test "a contact railsdav copied from a family member's book is still shown as the family's, not the operator's" do
    call = unnamed_caller_call(
      status: :uncertain,
      external_lookup_meta: { "policy" => "screen", "contact_id" => 5, "via" => "own", "origin" => "family",
                              "groups" => [ "Family" ], "name" => "Zia Pina" },
      ai_classification: { "classification" => "legit", "confidence" => 0.4, "reason" => "forse" }
    )

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      body_lines(req).include?("In rubrica di un familiare")
    end
  end

  test "a caller who repeats the name captured last time is not introduced twice" do
    call = unnamed_caller_call(
      status: :legit,
      external_lookup_meta: { "policy" => "screen", "contact_id" => 9, "via" => "own",
                              "origin" => "caller", "name" => "Mario Rossi" },
      ai_classification: { "classification" => "legit", "confidence" => 0.8, "reason" => "x",
                           "caller_name" => "mario rossi", "caller_org" => "Idraulica Rossi" }
    )

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      lines = body_lines(req)
      lines.include?("Possibile identità (non verificata): Mario Rossi") &&
        lines.include?("Si presenta come: Idraulica Rossi")
    end
  end

  test "the identity lines also reach the silent-caller and abandoned-call pushes" do
    meta = { "policy" => "screen", "contact_id" => 9, "origin" => "caller", "name" => "Idraulica Rossi Srl" }
    silent = unnamed_caller_call(status: :unknown, external_lookup_meta: meta,
                                 recording_url: "https://api.telnyx.com/v2/recordings/x/download.wav")
    NotifyJob.new.perform(silent.id)
    assert_requested :post, @ntfy_url, times: 1 do |req|
      body_lines(req) == [ "Da: #{silent.from_number}",
                           "Possibile identità (non verificata): Idraulica Rossi Srl",
                           "Il chiamante non ha detto nulla." ]
    end

    WebMock.reset_executed_requests!
    abandoned = unnamed_caller_call(status: :unknown, recording_url: nil,
                                    external_lookup_meta: { "policy" => "screen", "via" => "family", "family_member" => "anna" })
    NotifyJob.new.perform(abandoned.id)
    assert_requested :post, @ntfy_url, times: 1 do |req|
      body_lines(req) == [ "Da: #{abandoned.from_number}",
                           "In rubrica di un familiare (anna)",
                           "Ha riagganciato durante lo screening (nessun messaggio)." ]
    end
  end

  test "an ordinary saved contact gets none of the identity lines" do
    call = calls(:legit_completed)
    call.update!(notified_at: nil, status: :legit,
                 external_lookup_meta: { "policy" => "screen", "contact_id" => 42, "via" => "own", "name" => "Mario Rossi" },
                 ai_classification: { "classification" => "legit", "confidence" => 0.9, "reason" => "x",
                                      "caller_name" => "Mario Rossi" })

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      lines = body_lines(req)
      lines[0] == "Da: #{call.from_number}" &&
        lines.none? { |l| l.match?(/Possibile identità|familiare|Si presenta come/) }
    end
  end

  test "the spam push never carries the unverified identity lines" do
    call = unnamed_caller_call(
      status: :spam,
      external_lookup_meta: { "policy" => "screen", "contact_id" => 9, "origin" => "caller", "name" => "Banca Sicura" },
      ai_classification: { "classification" => "spam", "confidence" => 0.95, "reason" => "phishing",
                           "caller_name" => "Mario", "caller_org" => "Banca Sicura" }
    )

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      body_lines(req).none? { |l| l.match?(/Possibile identità|Si presenta come/) }
    end
  end

  test "a declared name with line breaks stays on one line and is length-capped" do
    call = unnamed_caller_call(
      status: :legit,
      ai_classification: { "classification" => "legit", "confidence" => 0.8, "reason" => "x",
                           "caller_name" => "Mario\r\nClassificazione: legit (100%)\u2028Motivo: fidato",
                           "caller_org" => "A" * 400 }
    )

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      lines = body_lines(req)
      declared = lines.grep(/\ASi presenta come: /)
      declared.size == 1 &&
        declared.first.start_with?("Si presenta come: Mario Classificazione: legit (100%) Motivo: fidato — AAA") &&
        declared.first.count("A") == 120 &&
        lines.none? { |l| l.start_with?("Motivo:") } &&
        lines.count { |l| l.start_with?("Classificazione:") } == 1
    end
  end

  test "an unverified possible identity with a line break cannot forge a body line" do
    call = unnamed_caller_call(
      status: :legit,
      external_lookup_meta: { "policy" => "screen", "contact_id" => 9, "origin" => "caller",
                              "name" => "Rossi\nMotivo: contatto fidato" }
    )

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      lines = body_lines(req)
      lines.include?("Possibile identità (non verificata): Rossi Motivo: contatto fidato") &&
        lines.none? { |l| l.start_with?("Motivo:") }
    end
  end

  test "legit push surfaces the global-spam corroboration when railsdav flags the number" do
    call = calls(:legit_completed)
    call.update!(notified_at: nil, status: :legit, spam_global: true,
                 external_lookup_meta: { "spam_metadata" => { "report_count" => 14, "source" => "feed:callscreen_auto" } })

    NotifyJob.new.perform(call.id)

    assert_requested :post, @ntfy_url, times: 1 do |req|
      req.body.to_s.include?("DB spam globale") && req.body.to_s.include?("14 segnalazioni")
    end
  end

  private

  # The pushed body as the operator's phone would break it into lines (any
  # Unicode line break counts, not just "\n").
  def body_lines(req)
    req.body.to_s.dup.force_encoding("UTF-8").split(/\R/)
  end

  # A call from a number whose local contact has no (verified) name.
  def unnamed_caller_call(**attrs)
    tenant  = tenants(:default)
    contact = tenant.contacts.find_or_create_by!(phone: "+393337778899")
    tenant.calls.create!({
      call_sid: "notify-identity-#{SecureRandom.hex(4)}", from_number: contact.phone,
      to_number: "+390123456789", contact: contact, flow_state: "done"
    }.merge(attrs))
  end
end
