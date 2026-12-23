require "test_helper"
require_relative "../support/ntfy_push_helper"

class RingNotifierTest < ActiveSupport::TestCase
  include NtfyPushHelper

  setup do
    @tenant = tenants(:default)
    @tenant.update!(admin_locale: "it")
  end

  test "a saved contact is announced by name, with nothing to tap but the call page" do
    pushes = capture_pushes
    call = ringing_call(contact: contacts(:regular), routing: { "disposition" => "ring", "basis" => "contact" },
                        external_lookup_meta: { "contact_id" => 7, "via" => "own", "name" => "Mario Rossi" })

    assert RingNotifier.push(call)

    push = pushes.sole
    assert_equal "📲 Mario Rossi ti sta chiamando", push_title(push)
    assert_equal [ "Da: +393332222222" ], push_lines(push)
    assert_equal "high", push.headers["Priority"]
    assert_equal "telephone_receiver", push.headers["Tags"]
    assert_equal "#{ENV["APP_DOMAIN"]}/admin/calls/#{call.id}", push.headers["Click"]
    assert_empty push_buttons(push)
    assert_nil call.reload.notified_at, "the push about the outcome must still go out"
  end

  test "a stranger let in by the open mode is announced as such and can be blocked" do
    pushes = capture_pushes
    call = ringing_call(from_number: "+390212345678", routing: { "disposition" => "ring", "basis" => "mode", "mode" => "open" })

    assert RingNotifier.push(call)

    push = pushes.sole
    assert_equal "📲 +390212345678 ti sta chiamando", push_title(push)
    assert_equal [ "Da: +390212345678", "Fisso · Milano",
                   "Non è tra i tuoi contatti: passa perché aspetti una chiamata." ], push_lines(push)
    assert_equal [ "Blocca" ], button_labels(push)
  end

  test "a saved contact let through by the open mode is not called a stranger" do
    pushes = capture_pushes
    RingNotifier.push(ringing_call(contact: contacts(:regular), routing: { "disposition" => "ring", "basis" => "mode", "mode" => "open" },
                                   external_lookup_meta: { "contact_id" => 7, "via" => "own", "policy_source" => "addressbook" }))

    assert_equal [ "Da: +393332222222" ], push_lines(pushes.sole)
    assert_empty push_buttons(pushes.sole)
  end

  test "a withheld number in open mode has no button" do
    pushes = capture_pushes
    RingNotifier.push(ringing_call(from_number: "anonymous", routing: { "disposition" => "ring", "basis" => "mode" }))

    assert_equal "📲 Numero nascosto ti sta chiamando", push_title(pushes.sole)
    assert_empty push_buttons(pushes.sole)
  end

  test "an owner who turned pushes off gets none" do
    @tenant.update!(ntfy_url: "disabled")

    assert RingNotifier.push(ringing_call)

    assert_not_requested :post, /./
  end

  test "never raises: ntfy down, ntfy slow, or no usable call" do
    call = ringing_call
    stub_request(:post, ENV["NTFY_URL"]).to_return(status: 503)
    refute RingNotifier.push(call)
    stub_request(:post, ENV["NTFY_URL"]).to_timeout
    refute RingNotifier.push(call)
    refute RingNotifier.push(nil)
  end

  private

  def ringing_call(**attrs)
    @tenant.calls.create!({ call_sid: "ring-#{SecureRandom.hex(4)}", from_number: attrs[:contact]&.phone || "+393337778899",
                            flow_state: "transfer_dialing" }.merge(attrs))
  end
end
