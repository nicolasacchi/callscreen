require "test_helper"

class NotSpamTest < ActiveSupport::TestCase
  setup do
    @owner = tenants(:default)
    @call = calls(:spam_completed)
  end

  test "from the console: clears the call, unblocks the number and records who did it" do
    assert NotSpam.call(@call, actor: @owner)

    assert @call.reload.legit?
    refute contacts(:spammer).reload.blacklisted?
    [ [ "mark_legit", @call ], [ "set_call_policy", contacts(:spammer) ] ].each do |action, subject|
      log = AuditLog.where(action: action, subject_type: subject.class.name, subject_id: subject.id).sole
      assert_equal @owner.id, log.actor_id
      assert_equal "console", log.metadata["source"]
    end
  end

  test "never touches the same number of another owner" do
    theirs = tenants(:other).contacts.create!(phone: @call.from_number, blacklisted: true)
    NotSpam.call(@call, actor: @owner)
    assert theirs.reload.blacklisted?
  end

  test "leaves the choice for a number that is not blocked alone" do
    contacts(:spammer).update!(blacklisted: false, whitelisted: true)
    assert NotSpam.call(@call, actor: @owner)
    assert contacts(:spammer).reload.whitelisted?
  end

  test "ends the spam response the caller is still hearing" do
    @call.update!(flow_state: "troll_playing", call_control_id: "v3:troll")
    hangup = stub_request(:post, "https://api.telnyx.com/v2/calls/v3:troll/actions/hangup").to_return(status: 200, body: "{}")
    NotSpam.call(@call, actor: @owner)
    assert_requested hangup, times: 1
    assert_equal "done", @call.reload.flow_state
  end
end
