require "test_helper"
require_relative "../support/ntfy_push_helper"

class NotifyJobTest < ActiveJob::TestCase
  include NtfyPushHelper

  SAVED = { "contact_id" => 7, "via" => "own", "policy" => "allow", "name" => "Mario Rossi" }.freeze
  STRANGER = "+390212345678"
  OVER_BURST_LIMIT = { status: :spam, ai_classification_source: "rate_limit",
                       ai_classification: { "classification" => "spam", "confidence" => 1.0, "reason" => "Rate limited" } }.freeze

  setup do
    tenants(:default).update!(admin_locale: "it")
    # Loaded a moment ago: a new call from one of their numbers would be a repeated one.
    Call.update_all(created_at: 1.day.ago)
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
      req.body.to_s.include?("Affidabilità: 90%")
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
        req.body.to_s.include?("Ha riagganciato prima di dire chi è.") &&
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
        req.body.to_s.include?("potrebbe essere spam")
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
      lines.first(4) == [ "Da: #{call.from_number}", "Cellulare",
                          "Possibile identità (non verificata): Idraulica Rossi Srl",
                          "Si presenta come: Mario Rossi — Idraulica Rossi" ]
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
      lines.first(3) == [ "Da: #{call.from_number}", "Cellulare", "In rubrica di un familiare (anna)" ] &&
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
      lines.include?("L'assistente non è riuscito a valutare questa chiamata.") &&
        lines.none? { |l| l.match?(/potrebbe essere spam|Affidabilità|Motivo|timeout/) }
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
      body_lines(req) == [ "Da: #{silent.from_number}", "Cellulare",
                           "Possibile identità (non verificata): Idraulica Rossi Srl",
                           "Il chiamante non ha detto nulla." ]
    end

    WebMock.reset_executed_requests!
    silent.update!(created_at: 1.hour.ago)
    abandoned = unnamed_caller_call(status: :unknown, recording_url: nil,
                                    external_lookup_meta: { "policy" => "screen", "via" => "family", "family_member" => "anna" })
    NotifyJob.new.perform(abandoned.id)
    assert_requested :post, @ntfy_url, times: 1 do |req|
      body_lines(req) == [ "Da: #{abandoned.from_number}", "Cellulare",
                           "In rubrica di un familiare (anna)",
                           "Ha riagganciato prima di dire chi è." ]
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
        lines.none? { |l| l.match?(/Possibile identità|familiare|Si presenta come|Cellulare/) }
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
        declared.first.end_with?("A…") && declared.first.count("A") == 119 &&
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
      req.body.to_s.include?("lista spam condivisa") && req.body.to_s.include?("14 segnalazioni")
    end
  end

  # === Saved contacts, open mode, unanswered rings ===

  test "a saved contact who hung up without a message is a missed call, not a low-priority stranger" do
    push = notify(contact: contacts(:regular), status: :unknown, external_lookup_meta: SAVED,
                  routing: { "disposition" => "voicemail", "basis" => "contact" })

    assert_equal "📞 Chiamata persa: Mario Rossi", push_title(push)
    assert_equal "default", push.headers["Priority"]
    assert_equal [ "Da: +393332222222", "Non ha lasciato un messaggio." ], push_lines(push)
    assert_equal [ "Richiama", "WhatsApp", "Filtra" ], button_labels(push)
  end

  test "a ring nobody answered is reported as such" do
    push = notify(contact: contacts(:regular), status: :unknown, external_lookup_meta: SAVED,
                  routing: { "disposition" => "ring", "basis" => "contact", "ring" => "no_answer" })

    assert_equal [ "Da: +393332222222", "Il telefono ha squillato, ma non ha risposto nessuno.",
                   "Non ha lasciato un messaggio." ], push_lines(push)
  end

  test "a phone that never rang is not reported as unanswered" do
    push = notify(contact: contacts(:regular), status: :unknown, external_lookup_meta: SAVED,
                  routing: { "disposition" => "ring", "basis" => "contact", "ring_skip" => "already_rang" })

    assert_equal [ "Da: +393332222222", "Non ha lasciato un messaggio." ], push_lines(push)
  end

  test "a stranger let through by the open mode who was missed gets default priority and the reason" do
    push = notify(from_number: "+390212345678", status: :unknown,
                  routing: { "disposition" => "ring", "basis" => "mode", "mode" => "open", "ring" => "no_answer" })

    assert_equal "📞 Chiamata persa: +390212345678", push_title(push)
    assert_equal "default", push.headers["Priority"]
    assert_equal [ "Da: +390212345678", "Fisso · Milano",
                   "Non è tra i tuoi contatti: è passato perché aspettavi una chiamata.",
                   "Il telefono ha squillato, ma non ha risposto nessuno.",
                   "Non ha lasciato un messaggio." ], push_lines(push)
    assert_equal [ "Richiama", "Fallo passare", "Spam" ], button_labels(push)
  end

  test "a saved contact's message never carries a verdict, whatever the AI thought" do
    verdict = { "classification" => "spam", "confidence" => 0.4, "reason" => "tono commerciale", "summary" => "Chiede di richiamare." }
    %i[legit uncertain spam].each.with_index(1) do |status, hours|
      push = notify(contact: contacts(:regular), status: status, created_at: hours.hours.ago,
                    external_lookup_meta: SAVED, ai_classification: verdict,
                    screening_transcript: "Richiamami", routing: { "disposition" => "screen", "basis" => "addressbook" })

      assert_equal [ "Da: +393332222222", "Chiede di richiamare.", "«Richiamami»" ], push_lines(push), status
      assert_equal "📨 Mario Rossi ha lasciato un messaggio", push_title(push) unless status == :spam
    end
  end

  test "a saved contact who was missed in open mode is not called a stranger" do
    push = notify(contact: contacts(:regular), status: :unknown, external_lookup_meta: SAVED.merge("policy" => "screen"),
                  routing: { "disposition" => "ring", "basis" => "mode", "mode" => "open", "ring" => "no_answer" })

    assert_equal [ "Da: +393332222222", "Il telefono ha squillato, ma non ha risposto nessuno.",
                   "Non ha lasciato un messaggio." ], push_lines(push)
  end

  test "the spam push says when the number has just been blocked automatically" do
    contact = contacts(:unknown)
    contact.update!(blacklisted: true)
    AuditLog.record(action: "auto_blacklist", subject: contact, tenant: contact.tenant, spam_count: 3)
    line = "🚫 Troppe chiamate di spam: ho bloccato questo numero. Se è un errore, tocca «Non è spam»."

    earlier = notify(contact: contact, status: :spam, created_at: 1.minute.ago)
    assert_includes push_lines(earlier), line
    assert_equal [ "Non è spam", "Segnala a tutti" ], button_labels(earlier)

    refute_includes push_lines(notify(contact: contact, status: :spam, created_at: 1.minute.from_now)), line
  end

  test "a contact known only to the local copy is treated as known" do
    push = notify(contact: contacts(:vip), status: :unknown, routing: { "disposition" => "ring", "basis" => "whitelist", "ring" => "no_answer" })

    assert_equal "📞 Chiamata persa: Doctor", push_title(push)
    assert_equal [ "Richiama", "WhatsApp", "Filtra" ], button_labels(push)
  end

  test "a withheld number is named as such" do
    push = notify(from_number: "anonymous", status: :unknown, routing: { "disposition" => "screen" })

    assert_equal "📞 Chiamata persa: Numero nascosto", push_title(push)
    assert_equal "Da: Numero nascosto", push_lines(push).first
    assert_equal [ "Spam" ], button_labels(push)
  end

  test "a long name with separators, quotes, emoji and line breaks keeps the title whole" do
    contacts(:regular).update!(name: "Rossi, \"Mario\"; 🎉\r\nX-Evil: 1 #{"a" * 200}")
    push = notify(contact: contacts(:regular), status: :legit, external_lookup_meta: SAVED, screening_transcript: "Ciao")

    assert_match(/\A📨 Rossi, "Mario"; 🎉 X-Evil: 1 a+… ha lasciato un messaggio\z/, push_title(push))
    refute push.headers.key?("X-Evil")
    assert_equal 3, push_buttons(push).size
  end

  test "the push is written in the owner's language" do
    tenants(:default).update!(admin_locale: "en")
    push = notify(contact: contacts(:regular), status: :unknown, external_lookup_meta: SAVED,
                  routing: { "disposition" => "ring", "ring" => "no_answer" })

    assert_equal "📞 Missed call: Mario Rossi", push_title(push)
    assert_equal [ "From: +393332222222", "The phone rang, but nobody answered.", "They left no message." ], push_lines(push)
    assert_equal [ "Call back", "WhatsApp", "Screen" ], button_labels(push)
  end

  # === Repeated calls ===

  test "a stranger who keeps hanging up is announced as insistent, loudly at the second, fourth and eighth call" do
    pushes = (0..9).map { |minute| notify(from_number: STRANGER, status: :unknown, created_at: (9 - minute).minutes.ago) }

    assert_equal %w[low high low high low low low high low low], pushes.map { |push| push.headers["Priority"] }
    assert_equal "Da: #{STRANGER}", push_lines(pushes.first).first
    assert_equal "Seconda chiamata in 1 minuto", push_lines(pushes.second).first
    assert_equal "Terza chiamata in 2 minuti", push_lines(pushes.third).first
    assert_equal "Nona chiamata in 8 minuti", push_lines(pushes[8]).first
    assert_equal "📞 Chiamata persa: #{STRANGER}", push_title(pushes.third)
  end

  test "the first message of an insistent caller is as loud as any other, the next one is not" do
    3.downto(2) { |minutes| notify(from_number: STRANGER, status: :unknown, created_at: minutes.minutes.ago) }
    said = { from_number: STRANGER, status: :legit, screening_transcript: "Sono al pronto soccorso" }

    assert_equal "high", notify(**said, created_at: 1.minute.ago).headers["Priority"]
    notify(**said, created_at: 40.seconds.ago)
    assert_equal "low", notify(**said, created_at: 20.seconds.ago).headers["Priority"]
  end

  test "more calls than there are words for" do
    tenants(:default).update!(admin_locale: "en")
    10.times { |i| repeated_call(created_at: (300 - i).seconds.ago) }
    push = notify(from_number: STRANGER, status: :unknown)

    assert_equal "11 calls in 5 minutes", push_lines(push).first
    assert_equal "low", push.headers["Priority"]
  end

  test "a call centre that redials stays quiet" do
    spam = { from_number: STRANGER, status: :spam, ai_classification_source: "llm",
             ai_classification: { "classification" => "spam", "confidence" => 0.95, "reason" => "vendita" } }
    notify(**spam, created_at: 2.minutes.ago)
    push = notify(**spam)

    assert_equal "low", push.headers["Priority"]
    assert_equal "Da: #{STRANGER}", push_lines(push).first
  end

  test "a caller over the burst limit is insistent, not a spammer" do
    3.downto(1) { |minutes| repeated_call(created_at: minutes.minutes.ago) }
    push = notify(from_number: STRANGER, **OVER_BURST_LIMIT)

    assert_equal "🔁 Continua a chiamare: #{STRANGER}", push_title(push)
    assert_equal [ "Quarta chiamata in 3 minuti", "Da: #{STRANGER}", "Fisso · Milano",
                   "Non l'ho fatta passare: chiama troppo spesso." ], push_lines(push)
    assert_equal "high", push.headers["Priority"]
    refute push.headers.key?("Tags"), "ntfy would put a second emoji before the title"
  end

  test "a caller over the burst limit with an earlier spam verdict stays a silent spam push" do
    repeated_call(created_at: 2.days.ago, status: :spam, ai_classification_source: "llm",
                  ai_classification: { "classification" => "spam", "confidence" => 0.9 })
    3.downto(1) { |minutes| repeated_call(created_at: minutes.minutes.ago) }
    push = notify(from_number: STRANGER, **OVER_BURST_LIMIT)

    assert_equal "📵 Spam: #{STRANGER}", push_title(push)
    assert_equal [ "Da: #{STRANGER}", "Fisso · Milano", "Non l'ho fatta passare: chiama troppo spesso." ], push_lines(push)
    assert_equal "low", push.headers["Priority"]
  end

  test "withheld callers over the burst limit are not taken for one person" do
    push = notify(from_number: "anonymous", **OVER_BURST_LIMIT)

    assert_equal "📞 Chiamata persa: Numero nascosto", push_title(push)
    assert_equal "Non l'ho fatta passare: troppe chiamate con numero nascosto in pochi minuti.", push_lines(push).last
    assert_equal "low", push.headers["Priority"]
  end

  # === Late transcripts and other languages ===

  test "a push sent again because the words arrived later does not pass for a new call" do
    repeated_call(created_at: 3.hours.ago - 3.minutes)
    push = notify_answering({ late_transcript?: true }, from_number: STRANGER, status: :completed,
                            voicemail_transcript: "Richiamami", created_at: 3.hours.ago)

    assert_equal [ "Ora c'è la trascrizione: non è una nuova chiamata.", "Da: #{STRANGER}" ], push_lines(push).first(2)
    assert_includes push_lines(push), "«Richiamami»"
    assert_equal "high", push.headers["Priority"]
  end

  test "words in another language say which one" do
    push = notify_answering({ spoken_language_name: "francese" }, from_number: STRANGER, status: :legit,
                            screening_transcript: "Bonjour")

    assert_includes push_lines(push), "In francese: «Bonjour»"
  end

  # === Quiet mode ===

  test "in quiet mode a stranger's message arrives without a sound" do
    quiet!

    assert_equal "low", notify(from_number: STRANGER, status: :legit, screening_transcript: "Buonasera").headers["Priority"]
  end

  test "in quiet mode a stranger who calls again is still heard" do
    quiet!
    repeated_call(created_at: 4.minutes.ago)
    push = notify(from_number: STRANGER, status: :unknown)

    assert_equal "high", push.headers["Priority"]
    assert_equal "Seconda chiamata in 4 minuti", push_lines(push).first
  end

  test "in quiet mode callers the owner chose to let through are still heard" do
    quiet!
    message = { status: :completed, voicemail_transcript: "Richiamami" }

    whitelisted = notify(**message, contact: contacts(:vip), routing: { "disposition" => "ring", "basis" => "whitelist", "ring" => "no_answer" })
    group = notify(**message, contact: contacts(:regular), external_lookup_meta: SAVED,
                   routing: { "disposition" => "ring", "basis" => "group", "ring" => "no_answer" })
    book = notify(**message, from_number: STRANGER, external_lookup_meta: SAVED,
                  routing: { "disposition" => "voicemail", "basis" => "addressbook", "mode" => "quiet" })

    assert_equal %w[high high low], [ whitelisted, group, book ].map { |push| push.headers["Priority"] }
  end

  test "an insistent caller with an unsure spam verdict or a single report is heard by day, never in quiet mode" do
    unsure = { status: :spam, ai_classification_source: "llm", ai_classification: { "classification" => "spam", "confidence" => 0.5 } }
    reported = { status: :unknown, spam_global: true, external_lookup_meta: { "spam_metadata" => { "report_count" => 1 } } }
    priorities = lambda do
      [ unsure, reported ].map.with_index do |attributes, i|
        number = "+39021234560#{i}"
        repeated_call(**attributes, from_number: number, created_at: 4.minutes.ago)
        notify(**attributes, from_number: number).headers["Priority"]
      end
    end

    assert_equal %w[high high], priorities.call
    Call.update_all(created_at: 1.day.ago)
    quiet!
    assert_equal %w[low low], priorities.call
  end

  test "in quiet mode a late transcript makes no second sound, whoever called" do
    quiet!
    push = notify_answering({ late_transcript?: true }, from_number: contacts(:vip).phone, contact: contacts(:vip),
                            status: :completed, voicemail_transcript: "Richiamami", created_at: 3.hours.ago)

    assert_equal "low", push.headers["Priority"]
  end

  test "the mode that counts is the one when the push is sent" do
    quiet!(until_time: 1.minute.ago)

    assert_equal "high", notify(from_number: STRANGER, status: :legit, screening_transcript: "Buongiorno",
                                routing: { "disposition" => "screen", "mode" => "quiet" }).headers["Priority"]
  end

  test "a priority the owner has set wins over quiet mode" do
    quiet!
    tenants(:default).update!(ntfy_priority: "max")

    assert_equal "max", notify(from_number: STRANGER, status: :legit, screening_transcript: "Buonasera").headers["Priority"]
  end

  private

  # Creates a finished call, runs the job and returns the push it sent.
  def notify(**attrs)
    pushes = capture_pushes
    call = tenants(:default).calls.create!({ call_sid: "notify-#{SecureRandom.hex(4)}", flow_state: "done",
                                             from_number: attrs[:contact]&.phone }.merge(attrs))
    NotifyJob.new.perform(call.id)
    pushes.sole
  end

  # As `notify`, for a call that gives these answers.
  def notify_answering(answers, **attrs)
    call = repeated_call(**attrs)
    answers.each { |name, answer| call.define_singleton_method(name) { answer } }
    pushes = capture_pushes
    Call.define_singleton_method(:find) { |*| call }
    NotifyJob.new.perform(call.id)
    pushes.sole
  ensure
    Call.singleton_class.remove_method(:find)
  end

  def repeated_call(**attrs)
    tenants(:default).calls.create!(call_sid: "notify-#{SecureRandom.hex(4)}", flow_state: "done",
                                    **{ from_number: STRANGER, status: :unknown }.merge(attrs))
  end

  def quiet!(until_time: nil)
    tenants(:default).set_call_mode!("quiet", until_time)
  end

  alias_method :body_lines, :push_lines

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
