require "test_helper"

class ForwardPlanTest < ActiveSupport::TestCase
  MOBILE = "+393331234567"
  CALLER = "+393339876543"

  setup do
    @prev_forward_number = ENV["FORWARD_NUMBER"]
    ENV.delete("FORWARD_NUMBER")
  end

  teardown { ENV["FORWARD_NUMBER"] = @prev_forward_number }

  def plan(forward: MOBILE, mobile: MOBILE, headers: nil, from: CALLER)
    tenant = Tenant.new(forward_back_number: forward, mobile_number: mobile)
    ForwardPlan.for(tenant: tenant, sip_headers: headers, from: from)
  end

  def diverted(from: MOBILE, cause: nil)
    last = "<sip:+390999000001@example.com;user=phone#{";cause=#{cause}" if cause}>;index=1.1"
    [ { "name" => "History-Info", "value" => "<sip:#{from}@example.com;user=phone>;index=1, #{last}" } ]
  end

  test "a direct call rings the forward number" do
    [ nil, [] ].each do |headers|
      result = plan(headers: headers)
      assert result.ring?
      assert_nil result.skip
      assert_equal MOBILE, result.target
    end
  end

  test "the target falls back from the forward number to the mobile to FORWARD_NUMBER" do
    ENV["FORWARD_NUMBER"] = "+393330000009"

    assert_equal "+393330000001", plan(forward: "+393330000001").target
    assert_equal MOBILE, plan(forward: "").target
    assert_equal "+393330000009", plan(forward: nil, mobile: nil).target
  end

  test "without any number there is nothing to ring" do
    ENV["FORWARD_NUMBER"] = ""
    result = plan(forward: nil, mobile: nil)

    refute result.ring?
    assert_equal "no_target", result.skip
    assert_nil result.target
  end

  test "a call from the phone we would ring is not sent back to it" do
    assert_equal "own_number", plan(from: MOBILE).skip
    assert_equal "own_number", plan(forward: "333 1234567", from: MOBILE).skip
  end

  test "a phone that diverts every call is not rung" do
    result = plan(headers: diverted(cause: 302))

    refute result.ring?
    assert_equal "diverts_everything", result.skip
    assert_equal MOBILE, result.target
  end

  test "a phone the network has already tried is not rung again" do
    [ 404, 408, 480, 486, 487, 503, 603 ].each do |cause|
      assert_equal "already_rang", plan(headers: diverted(cause: cause)).skip, "cause #{cause}"
    end
  end

  test "a target stored in national format is still recognized as the diverting phone" do
    assert_equal "already_rang", plan(forward: "3331234567", headers: diverted(cause: 408)).skip
  end

  test "a diversion with a missing or unknown cause rings" do
    [ nil, 200, 999 ].each do |cause|
      assert plan(headers: diverted(cause: cause)).ring?, "cause #{cause.inspect}"
    end
  end

  test "a second phone rings however the mobile diverted the call" do
    [ 302, 408 ].each do |cause|
      result = plan(forward: "+393330000001", headers: diverted(cause: cause))
      assert result.ring?, "cause #{cause}"
      assert_equal "+393330000001", result.target
    end
  end

  test "a sip target always rings, even when its user part is the caller's or the diverting number" do
    [ "sip:phone@example.com", "sip:#{MOBILE}@example.com", "SIPS:#{MOBILE}@example.com" ].each do |sip|
      assert plan(forward: sip, headers: diverted(cause: 302)).ring?, sip
      assert plan(forward: sip, from: MOBILE).ring?, sip
      assert_equal sip, plan(forward: sip).target
    end
  end

  test "a withheld caller does not count as our own number" do
    [ "anonymous", "", nil ].each { |from| assert plan(from: from).ring?, from.inspect }
  end
end
