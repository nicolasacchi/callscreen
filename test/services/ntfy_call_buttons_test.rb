require "test_helper"

class NtfyCallButtonsTest < ActiveSupport::TestCase
  SAVED = { "contact_id" => 7, "via" => "own", "policy" => "allow", "name" => "Mario Rossi" }.freeze

  setup do
    @tenant = tenants(:default)
    @tenant.update!(admin_locale: "it")
  end

  test "a saved contact who was screened can be let through for good" do
    buttons = buttons_for(external_lookup_meta: SAVED, routing: { "disposition" => "screen" }, status: :legit)

    assert_equal [ "Richiama", "WhatsApp", "Fallo passare sempre" ], buttons.map { |b| b[:label] }
    assert_equal [ "tel:+393337778899", "https://wa.me/393337778899" ], buttons.first(2).map { |b| b[:url] }
    assert_action buttons.last, "/policy/allow", "policy_allow"
  end

  test "a saved contact who rang or left a message can be screened instead" do
    %w[ring voicemail].each do |disposition|
      buttons = buttons_for(external_lookup_meta: SAVED, routing: { "disposition" => disposition }, status: :completed)

      assert_equal [ "Richiama", "WhatsApp", "Filtra" ], buttons.map { |b| b[:label] }, disposition
      assert_action buttons.last, "/policy/screen", "policy_screen"
    end
  end

  test "an unknown caller, an unverified capture and a family contact get the choice between trust and spam" do
    [ nil, SAVED.merge("origin" => "caller"), { "via" => "family", "name" => "Zia Pina" } ].each do |meta|
      buttons = buttons_for(external_lookup_meta: meta, status: :uncertain)

      assert_equal [ "Richiama", "Fallo passare", "Spam" ], buttons.map { |b| b[:label] }, meta.inspect
      assert_action buttons.second, "/policy/allow", "policy_allow"
      assert_action buttons.third, "/spam", "mark_spam"
    end
  end

  test "spam can be cleared, reported or blocked" do
    buttons = buttons_for(status: :spam)

    assert_equal [ "Non è spam", "Segnala a tutti", "Blocca" ], buttons.map { |b| b[:label] }
    assert_action buttons.first, "/not_spam", "not_spam"
    assert_action buttons.second, "/report_spam_globally", "report_spam_globally"
    assert_action buttons.third, "/policy/block", "policy_block"
  end

  test "a number refused by the shared list or a rule can be let through: clearing the call would not do it" do
    %w[spam_db_global rule].each do |source|
      buttons = buttons_for(status: :spam, ai_classification_source: source)

      assert_equal [ "Non è spam", "Segnala a tutti", "Fallo passare" ], buttons.map { |b| b[:label] }, source
      assert_action buttons.third, "/policy/allow", "policy_allow"
    end
  end

  test "a number that is already blocked is not offered to be blocked" do
    contact = @tenant.contacts.create!(phone: "+393337778899", blacklisted: true)
    assert_equal [ "Non è spam", "Segnala a tutti" ], buttons_for(status: :spam, contact: contact).map { |b| b[:label] }
  end

  test "a known caller is never offered to be reported to everyone" do
    assert_equal [ "Non è spam", "Blocca" ], buttons_for(external_lookup_meta: SAVED, status: :spam).map { |b| b[:label] }
  end

  test "a withheld number offers nothing that would apply to every withheld caller" do
    assert_equal [ "Spam" ], buttons_for(from_number: "anonymous", status: :unknown).map { |b| b[:label] }
    assert_equal [ "Non è spam" ], buttons_for(from_number: "anonymous", status: :spam).map { |b| b[:label] }
  end

  test "a withheld caller's message can be settled, since there is room for the button" do
    message = { from_number: "anonymous", recording_url: "https://example.com/1.wav" }

    buttons = buttons_for(**message, status: :legit, screening_transcript: "Sono la dottoressa")
    assert_equal [ "Spam", "Fatto" ], buttons.map { |b| b[:label] }
    assert_action buttons.last, "/handled", "handled"

    assert_equal [ "Spam" ], buttons_for(**message, status: :unknown, voicemail_transcript: "").map { |b| b[:label] }
  end

  test "a caller rejected only for calling too often is treated like any other caller, not like spam" do
    Call.delete_all
    rejected = { status: :spam, ai_classification_source: "rate_limit" }

    assert_equal [ "Richiama", "Fallo passare", "Spam" ], buttons_for(**rejected).map { |b| b[:label] }
    assert_equal [ "Spam" ], buttons_for(**rejected, from_number: "anonymous").map { |b| b[:label] }

    buttons_for(status: :spam, ai_classification_source: "llm", created_at: 1.minute.ago)
    assert_equal "Non è spam", buttons_for(**rejected).first[:label]
  end

  test "with a number to call back the three places stay as they are" do
    buttons = buttons_for(status: :legit, recording_url: "https://example.com/1.wav")
    assert_equal [ "Richiama", "Fallo passare", "Spam" ], buttons.map { |b| b[:label] }
  end

  test "labels follow the owner's language" do
    @tenant.update!(admin_locale: "en")
    assert_equal [ "Call back", "Let through", "Spam" ], buttons_for(status: :legit).map { |b| b[:label] }
  end

  private

  def buttons_for(**attrs)
    @call = @tenant.calls.create!({ call_sid: "buttons-#{SecureRandom.hex(4)}", from_number: "+393337778899",
                                    flow_state: "done" }.merge(attrs))
    NtfyCallButtons.for(@call)
  end

  def assert_action(button, path, token_action)
    uri = URI.parse(button[:url])
    assert_equal "http", button[:action]
    assert_equal "/ntfy/calls/#{@call.id}#{path}", uri.path
    assert_equal({ call_id: @call.id, action: token_action },
                 NtfyActionToken.decode(Rack::Utils.parse_query(uri.query)["t"]))
  end
end
