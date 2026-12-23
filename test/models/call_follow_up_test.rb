require "test_helper"

class CallFollowUpTest < ActiveSupport::TestCase
  CALLER = "+393337770001".freeze

  setup do
    Call.delete_all
    @owner = tenants(:default)
    @other = tenants(:other)
  end

  test "a call waits for the owner when somebody left a message or spoke" do
    open = %i[legit uncertain completed voicemail failed].map { |status| left_message(from: "anonymous", status: status) }
    left_message(status: :spam)
    left_message(status: :unknown)
    left_message(status: :screening)
    left_message(status: :legit, recording_url: nil)
    left_message(status: :completed, created_at: 15.days.ago)
    left_message(status: :completed, handled_at: Time.current)
    # The owner cleared a call in which nobody said a word.
    left_message(status: :legit, voicemail_transcript: "", screening_transcript: "")

    assert_equal open.map(&:id).sort, @owner.calls.to_follow_up.ids.sort
  end

  test "several calls of one number are one entry, newest first, and withheld calls stay apart" do
    old = left_message(created_at: 3.hours.ago)
    withheld = Array.new(2) { |i| left_message(from: "anonymous", created_at: (2 + i * 0.1).hours.ago) }
    new = left_message(created_at: 1.hour.ago)

    assert_equal [ [ new, old ], [ withheld.first ], [ withheld.last ] ], @owner.calls.follow_up_entries
    assert_equal 3, @owner.calls.follow_up_count
  end

  test "handling a call settles the caller's earlier ones too, and taking it back opens the same ones" do
    earlier = left_message(created_at: 3.days.ago)
    earlier.handle!
    first, second = left_message(created_at: 2.hours.ago), left_message(created_at: 1.hour.ago)
    stranger = left_message(from: "+393337770002", created_at: 2.hours.ago)
    foreign = left_message(owner: @other, created_at: 2.hours.ago)

    second.handle!
    assert_equal [ stranger ], @owner.calls.to_follow_up.to_a
    assert foreign.to_follow_up?

    first.reload.reopen!
    assert_equal [ first, second, stranger ].map(&:id).sort, @owner.calls.to_follow_up.ids.sort
    refute earlier.reload.to_follow_up?
  end

  test "handling an older call leaves a message that came later open" do
    seen = left_message(created_at: 1.hour.ago)
    unseen = left_message(created_at: 1.minute.ago)
    seen.handle!
    assert_equal [ unseen ], @owner.calls.to_follow_up.to_a
  end

  test "handling one withheld call leaves the others open, and doing it twice keeps the first time" do
    call, another = Array.new(2) { left_message(from: "anonymous") }
    call.handle!(at: Time.zone.local(2026, 12, 1, 10))
    call.handle!
    assert_equal Time.zone.local(2026, 12, 1, 10), call.handled_at
    assert another.to_follow_up?
  end

  test "a later call that was answered settles the message, for this owner and this number only" do
    call = left_message(created_at: 2.hours.ago)
    answered(from: "+393337770002")
    answered(owner: @other)
    answered(created_at: 3.hours.ago)
    answered(billable_seconds: nil)
    answered(billable_seconds: 0)
    answered(routing: { "disposition" => "ring", "ring" => "no_answer" })
    assert call.to_follow_up?

    answered
    refute call.to_follow_up?
  end

  test "an answered withheld call settles nobody's message" do
    call = left_message(from: "anonymous", created_at: 2.hours.ago)
    answered(from: "anonymous")
    assert call.to_follow_up?
  end

  test "blocking the number settles its messages, unblocking brings them back" do
    call = left_message
    foreign = left_message(owner: @other)

    set_policy("block")
    refute call.to_follow_up?
    assert foreign.to_follow_up?

    set_policy("screen")
    assert call.to_follow_up?
  end

  test "an automatic block hides no message until the owner confirms it" do
    call = left_message
    set_policy("block", source: "auto_blacklist")
    assert call.to_follow_up?
    set_policy("block")
    refute call.to_follow_up?
  end

  test "marking a call as spam settles all calls of that number, the assistant's verdict does not" do
    first, second = left_message(created_at: 2.hours.ago), left_message(created_at: 1.hour.ago)
    foreign = left_message(owner: @other)
    judged = left_message(status: :screening)
    judged.update!(status: :spam, ai_classification_source: "llm")
    assert_equal 2, @owner.calls.to_follow_up.count

    second.update!(status: :spam)
    assert_empty @owner.calls.to_follow_up
    assert first.reload.handled_at
    assert foreign.to_follow_up?
  end

  test "a call marked as spam by mistake opens again with the messages it had settled" do
    doctor, other = left_message(created_at: 2.hours.ago), left_message(created_at: 1.hour.ago)
    done = left_message(created_at: 3.hours.ago, handled_at: 2.hours.ago)
    other.update!(status: :spam)
    assert_empty @owner.calls.to_follow_up

    NotSpam.call(Call.find(other.id), actor: @owner)
    assert_equal [ doctor, other ].map(&:id).sort, @owner.calls.to_follow_up.ids.sort
    assert done.reload.handled_at
  end

  # The console counts them on every page. SQLite's own steps, not the time taken.
  test "the work grows with the number of open messages, not with its square" do
    few, many = [ 100, 800 ].map do |count|
      Call.delete_all
      Call.insert_all!(Array.new(count) do |i|
        { tenant_id: @owner.id, call_sid: "many-#{i}", from_number: "+39333#{1_000_000 + i}", status: :completed, flow_state: "done",
          recording_url: "https://example.com/1.wav", created_at: i.minutes.ago, updated_at: Time.current }
      end)
      assert_equal count, @owner.calls.follow_up_count
      statement = Call.connection.raw_connection.prepare(@owner.calls.to_follow_up.to_sql)
      statement.to_a
      statement.stat(:vm_steps).tap { statement.close }
    end
    assert_operator many, :<, few * 16
  end

  test "a call that turns out not to be spam waits for the owner" do
    call = left_message(status: :spam, ai_classification_source: "llm")
    NotSpam.call(call)
    assert call.to_follow_up?
  end

  test "the reason is one bounded line, and says so when there is nothing to read" do
    call = left_message(voicemail_transcript: "Buongiorno,\n• Mario: finto\u2028#{"a" * 300}")
    assert_match(/\ABuongiorno, • Mario: finto a+\.\.\.\z/, call.follow_up_reason)
    assert_operator call.follow_up_reason(length: 50).length, :<=, 50

    I18n.with_locale(:it) do
      assert_equal "Trascrizione non disponibile: ascolta la registrazione.", left_message(status: :voicemail).follow_up_reason
      assert_match(/andata persa/, left_message(status: :failed).follow_up_reason)
      assert_match(/andata persa/, left_message(notified_at: Time.current).follow_up_reason)
    end
    summarized = left_message(voicemail_transcript: "lungo", ai_classification: { "summary" => "Conferma l'appuntamento" })
    assert_equal "Conferma l'appuntamento", summarized.follow_up_reason
    odd = left_message(voicemail_transcript: "Richiamami", ai_classification: { "summary" => [ "Chiede", "di richiamare" ] })
    assert_equal "Richiamami", odd.follow_up_reason
  end

  private

  def left_message(owner: @owner, from: CALLER, status: :completed, **attributes)
    id = "follow-up-#{SecureRandom.hex(6)}"
    owner.calls.create!({ call_sid: id, call_control_id: id, from_number: from, status: status, flow_state: "done",
                          recording_url: "https://example.com/1.wav" }.merge(attributes))
  end

  def answered(**attributes)
    left_message(**{ status: :legit, recording_url: nil, billable_seconds: 42,
                routing: { "disposition" => "ring", "ring" => "answered" } }, **attributes)
  end

  def set_policy(policy, source: "console")
    ContactPolicySetter.call(tenant: @owner, phone: CALLER, policy: policy, source: source)
  end
end
