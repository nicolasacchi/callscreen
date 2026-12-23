require "test_helper"

module Admin
  class CallingHelperTest < ActionView::TestCase
    tests Admin::CallingHelper

    OUTCOMES = [
      *%w[ringing answered no_answer].map { |ring| { "disposition" => "ring", "ring" => ring } },
      *%w[no_target own_number diverts_everything already_rang].map { |skip| { "disposition" => "voicemail", "ring_skip" => skip } },
      { "disposition" => "voicemail", "ring" => "no_answer" },
      { "disposition" => "voicemail" },
      { "disposition" => "screen" },
      { "disposition" => "spam" }
    ].freeze
    BASES = %w[contact group addressbook whitelist rule mode default].freeze

    test "every combination of outcome, reason and mode is explained in both languages" do
      I18n.available_locales.each do |locale|
        I18n.with_locale(locale) do
          OUTCOMES.product([ *BASES, nil ], [ "open", "quiet", nil ]).each do |outcome, basis, mode|
            routing = outcome.merge("basis" => basis, "mode" => mode, "group" => ("Family" if basis == "group")).compact
            sentences = explain(routing)
            assert_equal(basis ? 2 : 1, sentences.size, routing.inspect)
            sentences.each { |sentence| refute_match(/translation missing|%\{/i, sentence) }
          end
        end
      end
    end

    # The locale fallback would hide a missing Italian text behind the English one.
    test "every sentence exists in both languages itself" do
      keys = %w[screen spam ring.ringing ring.answered ring.no_answer voicemail.chosen voicemail.quiet voicemail.no_target
                voicemail.own_number voicemail.diverts_everything voicemail.already_rang
                voicemail.could_not_ring].map { |key| "routing.#{key}" }
      keys += %w[block.now block.clear allow.now allow.clear].map { |key| "old_choice.#{key}" }
      keys += BASES.map { |basis| "basis.#{basis}" }
      keys += Admin::CallingHelper::BLOCK_SOURCES.map { |source| "blocked.#{source}" }
      keys += %w[contact group addressbook local unreachable unreachable_default spam_list rule default].map { |source| "sources.#{source}" }
      keys += ContactPolicySetter::POLICIES.flat_map { |policy| [ "choices.#{policy}.label", "choices.#{policy}.hint" ] }
      I18n.available_locales.each do |locale|
        missing = keys.reject { |key| I18n.exists?("admin.calling.#{key}", locale, fallback: false) }
        assert_empty missing, locale
      end
    end

    test "a call that could not ring names the choice to let it through, not the voicemail" do
      I18n.with_locale(:en) do
        assert_equal "“Let through” applies to this contact.",
                     explain("disposition" => "voicemail", "basis" => "contact", "ring_skip" => "already_rang").last
        assert_equal "“Voicemail” applies to this contact.",
                     explain("disposition" => "voicemail", "basis" => "contact").last
      end
    end

    test "do not disturb is blamed only for calls it held back" do
      I18n.with_locale(:en) do
        assert_match(/Do not disturb/, explain("disposition" => "voicemail", "basis" => "addressbook", "mode" => "quiet").first)
        assert_no_match(/Do not disturb/, explain("disposition" => "voicemail", "basis" => "contact", "mode" => "quiet").first)
        always_voicemail = Call.new(routing: { "disposition" => "voicemail", "basis" => "addressbook", "mode" => "quiet" },
                                    external_lookup_meta: { "policy" => "voicemail" })
        assert_no_match(/Do not disturb/, routing_explanation(always_voicemail).first)
      end
    end

    test "a refused transfer is explained with the contact's real choice" do
      I18n.with_locale(:en) do
        call = Call.new(routing: { "disposition" => "voicemail", "basis" => "contact" },
                        external_lookup_meta: { "policy" => "allow" })
        assert_equal [ "The call went to voicemail because your phone could not be made to ring.",
                       "“Let through” applies to this contact." ], routing_explanation(call)

        call.external_lookup_meta = { "policy" => "voicemail" }
        assert_equal [ "The call went straight to voicemail.", "“Voicemail” applies to this contact." ],
                     routing_explanation(call)
      end
    end

    test "a blocked call says what blocked it" do
      I18n.with_locale(:en) do
        call = Call.new(routing: { "disposition" => "spam" }, ai_classification_source: "rate_limit")
        assert_equal [ "The call was blocked.", "The number had called too many times within a few minutes." ],
                     routing_explanation(call)
      end
    end

    test "a call from before routing was recorded has no explanation" do
      assert_empty routing_explanation(Call.new)
    end

    private

    def explain(routing) = routing_explanation(Call.new(routing: routing))
  end
end
