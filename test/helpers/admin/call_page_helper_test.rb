require "test_helper"

module Admin
  class CallPageHelperTest < ActionView::TestCase
    test "WhatsApp is offered for mobile numbers only" do
      assert_equal "https://wa.me/393331234567", whatsapp_url("+393331234567")
      [ "+390212345678", "anonymous", "", nil ].each { |number| assert_nil whatsapp_url(number) }
    end

    test "says when audio and transcript go, together or apart" do
      call = Call.new(created_at: Time.current, recording_local_path: "/x.wav", voicemail_transcript: "Ciao")
      both = CleanupRecordingsJob.deletion_date(call, "auto_delete_days").strftime("%d/%m/%Y")
      assert_equal I18n.t("admin.calls.show.retention.audio_and_text", date: both), call_retention_sentence(call)

      Setting.set("auto_delete_transcripts_days", "90")
      sentence = call_retention_sentence(call)
      assert_includes sentence, I18n.t("admin.calls.show.retention.audio", date: both)
      assert_includes sentence, CleanupRecordingsJob.deletion_date(call, "auto_delete_transcripts_days").strftime("%d/%m/%Y")

      assert_nil call_retention_sentence(Call.new(created_at: Time.current))
    end
  end
end
